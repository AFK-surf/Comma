defmodule SalixIM.Provider.LarkSuite.Docs do
  @moduledoc """
  Feishu and Lark cloud documents (Docx, including Docx pages in a wiki) through the
  connect's own tenant app.

  The connect's `tenant_access_token` is the default identity. The app can open a
  document only when the document is shared with a chat that includes the bot,
  shared with the app itself, or shared by link inside the tenant. A read or
  a content write (`update_doc`, `insert_doc_media`, the comment writes) that
  names a signed-in account runs as that person
  (`SalixIM.Provider.Feishu.Meetings.as_account/3`), and so does an access
  request (`feishu.request_doc_access`), which Feishu takes only from a person and
  which also names a spreadsheet or a Base. Creating, sharing and deleting
  run as the app only.

  Content reads and writes use Feishu's agent-oriented `docs_ai/v1` API, the
  same API the official [larksuite/cli](https://github.com/larksuite/cli) uses
  for `docs +fetch`, `+create`, and `+update`. Comments, collaborators, link
  sharing, media, and wiki discovery use the Drive, Docx block, and Wiki APIs
  that the CLI uses for the same purposes.

  Writes are never retried: an ambiguous provider result is reported as an
  unknown outcome.
  """

  import SalixIM.Provider.LarkSuite.Region, only: [operation: 2]
  import SalixIM.Provider.Util, only: [str: 1, int_or: 2, maybe_put: 3]

  alias SalixIM.Ports.AgentWorkspace

  @update_commands ~w(str_replace block_insert_after block_replace block_delete
                      block_copy_insert_after block_move_after overwrite append)
  @content_commands ~w(str_replace block_insert_after block_replace overwrite append)
  @formats ~w(markdown xml)
  @fetch_details ~w(simple with-ids full)
  @fetch_scopes ~w(full outline section range keyword)
  @perms ~w(view edit full_access)
  @request_perms ~w(view edit)
  @link_share_entities ~w(closed tenant_readable tenant_editable)
  @member_types %{
    "chat" => {"openchat", "chat"},
    "user" => {"openid", "user"},
    "department" => {"opendepartmentid", "department"}
  }

  # Content above this size is staged into the agent workspace instead of the
  # tool result; the result keeps a bounded head of it.
  @inline_content_bytes 60_000
  @content_head_chars 12_000
  @max_page_size 50
  @max_media_upload_bytes 20 * 1024 * 1024
  @create_task_polls 10
  @create_task_poll_ms 2_000

  def call(agent_id, connect, api, params, region) do
    case operation(api, region) do
      {:ok, operation} ->
        do_call(agent_id, connect, operation, params, region)

      _ ->
        {:error, "unsupported #{region.product} document api"}
    end
  end

  # ---------------------------------------------------------------------------
  # Reads
  # ---------------------------------------------------------------------------

  defp do_call(agent_id, connect, "fetch_doc", params, region) do
    with {:ok, ref} <- ref(params, region) do
      case fetch_doc(agent_id, connect, ref, params, region) do
        {:error, _reason} = error -> wiki_object_hint(connect, ref, error, region)
        ok -> ok
      end
    end
  end

  defp do_call(_agent_id, connect, "list_doc_comments", params, region) do
    with {:ok, ref} <- ref(params, region),
         {:ok, target} <- resolve(connect, ref, region),
         {:ok, page_token} <- page_token(params),
         {:ok, data} <-
           region.api.get(connect, "/drive/v1/files/#{segment(target.obj_token)}/comments", %{
             file_type: "docx",
             user_id_type: "open_id",
             is_solved: bool_param(params["is_solved"]),
             page_size: page_size(params),
             page_token: page_token
           }) do
      {:ok,
       %{
         "comments" => List.wrap(data["items"]),
         "has_more" => data["has_more"] == true,
         "next_page_token" => str(data["page_token"])
       }}
    end
  end

  defp do_call(_agent_id, connect, "list_doc_members", params, region) do
    with {:ok, ref} <- ref(params, region),
         {:ok, target} <- resolve(connect, ref, region),
         {:ok, public} <- public_setting(connect, target, region),
         {:ok, members} <- members(connect, target, region) do
      {:ok,
       %{
         "document" => document_summary(target),
         "link_share_entity" => str(public["link_share_entity"]),
         "permission_public" => public,
         "members" => members
       }}
    end
  end

  defp do_call(agent_id, connect, "fetch_doc_media", params, region) do
    with {:ok, ref} <- ref(params, region),
         :ok <- require_param(params, "file_token"),
         {:ok, target} <- resolve(connect, ref, region),
         {:ok, staged} <-
           region.files.stage_doc_media(agent_id, connect, target.obj_token, params["file_token"]) do
      {:ok, Map.put(staged, "file_token", str(params["file_token"]))}
    end
  end

  defp do_call(_agent_id, connect, "list_wiki_spaces", params, region) do
    with {:ok, page_token} <- page_token(params),
         {:ok, data} <-
           region.api.get(connect, "/wiki/v2/spaces", %{
             page_size: page_size(params),
             page_token: page_token
           }) do
      {:ok, page(data, "spaces")}
    end
  end

  defp do_call(_agent_id, connect, "list_wiki_nodes", params, region) do
    with :ok <- require_param(params, "space_id"),
         {:ok, page_token} <- page_token(params),
         {:ok, data} <-
           region.api.get(connect, "/wiki/v2/spaces/#{segment(params["space_id"])}/nodes", %{
             parent_node_token: str(params["parent_node_token"]),
             page_size: page_size(params),
             page_token: page_token
           }) do
      {:ok, page(data, "nodes")}
    end
  end

  # ---------------------------------------------------------------------------
  # Content writes
  # ---------------------------------------------------------------------------

  defp do_call(_agent_id, connect, "create_doc", params, region) do
    with {:ok, format} <- enum(params, "format", @formats, "markdown"),
         {:ok, content} <- create_content(params),
         {:ok, parent} <- parent(params, region),
         {:ok, share} <- share_target(params),
         {:ok, data} <-
           region.api.post(
             connect,
             "/docs_ai/v1/documents",
             %{"format" => format, "content" => content}
             |> maybe_put("parent_token", parent && parent.token)
           ),
         :ok <- operation_succeeded(data, "create", region),
         {:ok, data} <- await_create_task(connect, data, region),
         {:ok, document_id} <- created_document_id(data, region) do
      document = data["document"] || %{}

      result =
        %{
          "document_id" => document_id,
          "revision_id" => document["revision_id"],
          "url" => blank_default(document["url"], region.docx_url <> document_id),
          "warnings" => List.wrap(data["warnings"])
        }

      # A document in the app's own space is readable by no one until it is
      # shared. Its link stays closed, so the explicit share target is its
      # whole audience; a parent folder or wiki node supplies its own.
      if parent do
        {:ok, maybe_share_created(connect, document_id, share, result, region)}
      else
        close_created_link(connect, document_id, share, result, region)
      end
    end
  end

  defp do_call(_agent_id, connect, "update_doc", params, region) do
    with {:ok, ref} <- ref(params, region),
         {:ok, body} <- update_body(params),
         {:ok, data} <-
           region.api.put(connect, "/docs_ai/v1/documents/#{segment(ref.token)}", body),
         :ok <- operation_succeeded(data, "update", region) do
      {:ok,
       %{
         "result" => str(data["result"]),
         "revision_id" => get_in(data, ["document", "revision_id"]),
         "new_blocks" => List.wrap(get_in(data, ["document", "new_blocks"])),
         "updated_blocks_count" => data["updated_blocks_count"],
         "warnings" => List.wrap(data["warnings"]),
         "tips" => str(data["tips"])
       }}
    end
  end

  defp do_call(agent_id, connect, "insert_doc_media", params, region) do
    with {:ok, ref} <- ref(params, region),
         :ok <- require_param(params, "path"),
         {:ok, media_type} <- media_type(params),
         {:ok, upload} <- read_upload(agent_id, params["path"]),
         :ok <- validate_media_size(upload.size, region),
         {:ok, target} <- resolve(connect, ref, region) do
      insert_media(connect, target.obj_token, media_type, upload, params, region)
    end
  end

  # ---------------------------------------------------------------------------
  # Comments
  # ---------------------------------------------------------------------------

  defp do_call(_agent_id, connect, "add_doc_comment", params, region) do
    with {:ok, ref} <- ref(params, region),
         :ok <- require_param(params, "text"),
         {:ok, target} <- resolve(connect, ref, region),
         {:ok, data} <-
           region.api.post(
             connect,
             "/drive/v1/files/#{segment(target.obj_token)}/new_comments",
             %{
               "file_type" => "docx",
               "reply_elements" => [%{"type" => "text", "text" => comment_text(params["text"])}]
             }
             |> maybe_put(
               "anchor",
               if(str(params["block_id"]) != "", do: %{"block_id" => str(params["block_id"])})
             )
           ) do
      {:ok, %{"comment_id" => str(data["comment_id"]), "document" => document_summary(target)}}
    end
  end

  defp do_call(_agent_id, connect, "reply_doc_comment", params, region) do
    with {:ok, ref} <- ref(params, region),
         :ok <- require_param(params, "comment_id"),
         :ok <- require_param(params, "text"),
         {:ok, target} <- resolve(connect, ref, region),
         {:ok, data} <-
           region.api.post(
             connect,
             "/drive/v1/files/#{segment(target.obj_token)}/comments/#{segment(params["comment_id"])}/replies?" <>
               URI.encode_query(%{"file_type" => "docx"}),
             %{
               "content" => %{
                 "elements" => [
                   %{
                     "type" => "text_run",
                     "text_run" => %{"text" => comment_text(params["text"])}
                   }
                 ]
               }
             }
           ) do
      {:ok, %{"reply_id" => str(data["reply_id"]), "comment_id" => str(params["comment_id"])}}
    end
  end

  defp do_call(_agent_id, connect, "resolve_doc_comment", params, region) do
    with {:ok, ref} <- ref(params, region),
         :ok <- require_param(params, "comment_id"),
         {:ok, target} <- resolve(connect, ref, region),
         solved = params["solved"] != false and str(params["solved"]) != "false",
         {:ok, _data} <-
           region.api.patch(
             connect,
             "/drive/v1/files/#{segment(target.obj_token)}/comments/#{segment(params["comment_id"])}?" <>
               URI.encode_query(%{"file_type" => "docx"}),
             %{"is_solved" => solved}
           ) do
      {:ok, %{"comment_id" => str(params["comment_id"]), "is_solved" => solved}}
    end
  end

  # ---------------------------------------------------------------------------
  # Collaborators, link sharing, deletion
  # ---------------------------------------------------------------------------

  defp do_call(_agent_id, connect, "share_doc", params, region) do
    with {:ok, ref} <- ref(params, region),
         {:ok, member} <- member(params),
         :ok <- shareable(member, region),
         {:ok, perm} <- enum(params, "perm", @perms, "view"),
         {:ok, target} <- resolve(connect, ref, region),
         {:ok, data} <-
           add_member(connect, target.perm_token, target.perm_type, member, perm, region) do
      {:ok, %{"member" => data["member"] || data, "document" => document_summary(target)}}
    end
  end

  # Feishu takes an access request only from a person (user access token).
  # The owner's approval adds that person, never the app. A wiki page is
  # asked for by its node: its object cannot be looked up before access.
  defp do_call(_agent_id, connect, "request_doc_access", params, region) do
    with :ok <- as_person(connect, region),
         {:ok, ref} <- access_ref(params, region),
         {:ok, perm} <- enum(params, "perm", @request_perms, "view"),
         {:ok, _data} <-
           region.api.post(
             connect,
             "/drive/v1/permissions/#{segment(ref.token)}/members/apply?" <>
               URI.encode_query(%{"type" => ref.kind}),
             maybe_put(%{"perm" => perm}, "remark", blank_nil(params["remark"]))
           ) do
      {:ok, %{"doc" => ref.token, "doc_type" => ref.kind, "requested" => perm}}
    else
      {:error, reason} -> {:error, access_request_error(reason, region)}
    end
  end

  defp do_call(_agent_id, connect, "remove_doc_member", params, region) do
    with {:ok, ref} <- ref(params, region),
         {:ok, {member_type, kind, member_id}} <- member(params),
         {:ok, target} <- resolve(connect, ref, region),
         {:ok, _data} <-
           region.api.delete(
             connect,
             "/drive/v1/permissions/#{segment(target.perm_token)}/members/#{segment(member_id)}?" <>
               URI.encode_query(%{"type" => target.perm_type, "member_type" => member_type}),
             %{"type" => kind}
           ) do
      {:ok, %{"removed" => %{"member_type" => kind, "member_id" => member_id}}}
    end
  end

  defp do_call(_agent_id, connect, "update_doc_link_share", params, region) do
    with {:ok, ref} <- ref(params, region),
         {:ok, entity} <- enum(params, "link_share_entity", @link_share_entities, nil),
         {:ok, target} <- resolve(connect, ref, region),
         {:ok, data} <-
           set_link_share(connect, target.perm_token, target.perm_type, entity, region) do
      {:ok,
       %{"permission_public" => data["permission_public"] || %{"link_share_entity" => entity}}}
    end
  end

  defp do_call(_agent_id, connect, "delete_doc", params, region) do
    with {:ok, ref} <- ref(params, region),
         :ok <- deletable(ref, region),
         {:ok, data} <-
           region.api.delete(connect, "/drive/v1/files/#{segment(ref.token)}?type=docx") do
      {:ok, %{"deleted" => ref.token, "task_id" => str(data["task_id"])}}
    end
  end

  defp do_call(_agent_id, _connect, _api, _params, region),
    do: {:error, "unsupported #{region.product} document api"}

  # A wiki node that holds a Base or spreadsheet is not a document. When its
  # fetch fails, one node lookup names the operations that read it instead.
  defp wiki_object_hint(connect, %{kind: "wiki"} = ref, error, region) do
    case resolve(connect, ref, region) do
      {:error, reason} = hint when is_binary(reason) ->
        if String.contains?(reason, [
             "#{region.provider}.get_base",
             "#{region.provider}.get_sheet"
           ]),
           do: hint,
           else: error

      _other ->
        error
    end
  end

  defp wiki_object_hint(_connect, _ref, error, _region), do: error

  defp fetch_doc(agent_id, connect, ref, params, region) do
    with {:ok, format} <- enum(params, "format", @formats, "markdown"),
         {:ok, detail} <- enum(params, "detail", @fetch_details, "simple"),
         {:ok, read_option} <- read_option(params),
         {:ok, data} <-
           region.api.post_read(
             connect,
             "/docs_ai/v1/documents/#{segment(ref.token)}/fetch",
             %{
               "format" => format,
               "extra_param" =>
                 Jason.encode!(%{
                   "enable_user_cite_reference_map" => true,
                   "include_comments" => true
                 }),
               "export_option" => export_option(detail)
             }
             |> maybe_put("read_option", read_option)
             |> maybe_put("revision_id", positive(params["revision_id"]))
           ),
         {:ok, result} <- fetch_result(agent_id, ref, format, data, region) do
      {:ok, result}
    end
  end

  # ---------------------------------------------------------------------------
  # Snapshot: one person's read of one document, for a copy kept elsewhere
  # ---------------------------------------------------------------------------

  @snapshot_url_bytes 2_048
  @token_rejected_codes ~w(99991661 99991663 99991665 99991668 99991677)
  # The sign-in or its app lacks a scope (`LarkSuite.API.provider_error/5`).
  @scope_missing_codes ~w(99991672 99991679)
  @access_denied_codes ~w(2889902 1770032 131006 1063002)
  @not_found_codes ~w(2889906 2889914 1770002 131005)
  # Links of what is not a Docx document: a Base, a spreadsheet, a legacy
  # document, a Drive file, a mind map or slides.
  @snapshot_other_kinds ~w(/doc/ /docs/ /base/ /sheets/ /file/ /mindnotes/ /slides/)

  @doc """
  The region of a document link that a person copies as a snapshot
  (`snapshot/3`): Feishu for an `https` link on `feishu.cn` or
  `larkoffice.com`, Lark for one on `larksuite.com`. Any other link is
  `:invalid_doc_url`, so no request goes to a host the link names.
  """
  @spec snapshot_region(term()) :: {:ok, map()} | {:error, :invalid_doc_url}
  def snapshot_region(url) when is_binary(url) and byte_size(url) <= @snapshot_url_bytes do
    uri = URI.parse(String.trim(url))
    host = String.downcase(uri.host || "")

    cond do
      uri.scheme != "https" or uri.userinfo != nil or uri.port not in [nil, 443] ->
        {:error, :invalid_doc_url}

      document_host?(host, SalixIM.Provider.LarkSuite.Region.feishu()) ->
        {:ok, SalixIM.Provider.LarkSuite.Region.feishu()}

      document_host?(host, SalixIM.Provider.LarkSuite.Region.lark()) ->
        {:ok, SalixIM.Provider.LarkSuite.Region.lark()}

      true ->
        {:error, :invalid_doc_url}
    end
  end

  def snapshot_region(_url), do: {:error, :invalid_doc_url}

  @doc """
  Reads the document at `url` as the person whose `user_access_token` it is,
  and nothing else: no app id, app secret or tenant token takes part, and a
  refused token is not replaced (`:reauthorization_required`). A wiki link is
  looked up once and must hold a Docx document. Answers the Docx document's
  token, title, revision and Markdown content (`docs_ai` fetch, `simple`
  detail: no block ids, styles or embedded media).

  Writes nothing: the caller keeps the content where it belongs.

  Errors: `:invalid_doc_url` (not a `/docx/` or `/wiki/` link of the
  region), `:unsupported_doc_type` (a Base, spreadsheet, legacy document or
  a wiki node that holds no Docx), `:reauthorization_required`, or
  `{:provider, message}`.
  """
  @spec snapshot(map(), String.t(), String.t()) ::
          {:ok, %{String.t() => term()}} | {:error, term()}
  def snapshot(region, user_access_token, url)
      when is_binary(user_access_token) and user_access_token != "" and is_binary(url) do
    # A member connect: the person's token or nothing (`LarkSuite.API`).
    connect = %{
      "provider" => region.provider,
      "member_only" => true,
      "user_access_token" => user_access_token
    }

    with {:ok, ref} <- snapshot_ref(url, region),
         {:ok, target} <- snapshot_target(connect, ref, region),
         {:ok, info} <-
           snapshot_call(fn ->
             region.api.get(connect, "/docx/v1/documents/#{segment(target.obj_token)}", %{})
           end),
         {:ok, data} <-
           snapshot_call(fn ->
             region.api.post_read(
               connect,
               "/docs_ai/v1/documents/#{segment(target.obj_token)}/fetch",
               %{
                 "format" => "markdown",
                 "extra_param" => Jason.encode!(%{"include_comments" => false}),
                 "export_option" => export_option("simple")
               }
             )
           end) do
      document = data["document"] || %{}
      meta = info["document"] || %{}
      node = target.node || %{}

      {:ok,
       %{
         "provider" => region.provider,
         "doc_token" => target.obj_token,
         "title" => blank_default(meta["title"], str(node["title"])),
         "revision_id" => document["revision_id"] || meta["revision_id"],
         "content" => if(is_binary(document["content"]), do: document["content"], else: "")
       }}
    end
  end

  def snapshot(_region, _token, _url), do: {:error, :reauthorization_required}

  defp snapshot_ref(url, region) do
    uri = URI.parse(String.trim(url))
    path = uri.path || ""

    cond do
      snapshot_region(url) != {:ok, region} -> {:error, :invalid_doc_url}
      token = path_token(path, "/docx/") -> snapshot_token(:docx, token)
      token = path_token(path, "/wiki/") -> snapshot_token(:wiki, token)
      Enum.any?(@snapshot_other_kinds, &path_token(path, &1)) -> {:error, :unsupported_doc_type}
      true -> {:error, :invalid_doc_url}
    end
  end

  defp snapshot_token(kind, token) do
    if token =~ ~r/\A[A-Za-z0-9_-]{8,64}\z/,
      do: {:ok, %{kind: Atom.to_string(kind), token: token, input: token}},
      else: {:error, :invalid_doc_url}
  end

  defp snapshot_target(connect, %{kind: "docx"} = ref, region), do: resolve(connect, ref, region)

  defp snapshot_target(connect, ref, region) do
    case snapshot_call(fn ->
           region.api.get(connect, "/wiki/v2/spaces/get_node", %{
             token: ref.token,
             obj_type: "wiki"
           })
         end) do
      {:ok, data} ->
        node = data["node"] || %{}

        case {str(node["obj_type"]), str(node["obj_token"])} do
          {"docx", obj_token} when obj_token != "" ->
            if obj_token =~ ~r/\A[A-Za-z0-9_-]{8,64}\z/,
              do:
                {:ok,
                 %{
                   kind: "wiki",
                   obj_token: obj_token,
                   node: Map.take(node, ~w(space_id node_token obj_token obj_type title))
                 }},
              else: {:error, {:provider, "wiki node names an invalid document"}}

          {"", _} ->
            {:error, {:provider, "#{region.product} wiki node lookup returned no document"}}

          {_other, _} ->
            {:error, :unsupported_doc_type}
        end

      error ->
        error
    end
  end

  # A person's token refused by the platform is theirs to renew: no other
  # identity is tried.
  defp snapshot_call(fun) do
    case fun.() do
      {:ok, data} when is_map(data) ->
        {:ok, data}

      {:ok, _other} ->
        {:error, {:provider, "unexpected response"}}

      {:error, reason} when is_binary(reason) ->
        scope = SalixIM.Provider.LarkSuite.API.missing_scope(reason)

        cond do
          is_binary(scope) -> {:error, {:doc_scope_missing, scope}}
          provider_code?(reason, @token_rejected_codes) -> {:error, :reauthorization_required}
          provider_code?(reason, @scope_missing_codes) -> {:error, {:doc_scope_missing, scope}}
          provider_code?(reason, @access_denied_codes) -> {:error, :doc_access_denied}
          provider_code?(reason, @not_found_codes) -> {:error, :doc_not_found}
          true -> {:error, {:provider, reason}}
        end

      {:error, reason} ->
        {:error, {:provider, inspect(reason)}}
    end
  end

  defp provider_code?(reason, codes),
    do: Enum.any?(codes, &String.contains?(reason, "error #{&1} "))

  # ---------------------------------------------------------------------------
  # Document references
  # ---------------------------------------------------------------------------

  def parse_ref(%{} = ref, _type, _region), do: {:ok, ref}

  def parse_ref(input, type, region) do
    raw = str(input)
    type = str(type)

    cond do
      raw == "" ->
        {:error, "doc is required: pass a #{region.product} document URL or token"}

      String.contains?(raw, "://") ->
        url_ref(raw, region)

      raw =~ ~r/^[A-Za-z0-9_-]{8,64}$/ ->
        case type do
          type when type in ["", "docx"] -> {:ok, %{kind: "docx", token: raw, input: raw}}
          "wiki" -> {:ok, %{kind: "wiki", token: raw, input: raw}}
          other -> {:error, "unsupported doc_type #{inspect(other)}; use docx or wiki"}
        end

      true ->
        {:error,
         "unsupported doc #{inspect(raw)}: pass a #{region.product} docx or wiki URL or token"}
    end
  end

  defp url_ref(raw, region) do
    uri = URI.parse(raw)
    host = String.downcase(uri.host || "")
    path = uri.path || ""

    cond do
      not document_host?(host, region) and opposite_document_host?(host, region) ->
        {:error, region.foreign_document_error}

      not document_host?(host, region) ->
        {:error,
         "unsupported document host #{inspect(host)}; pass a #{region.product} document URL"}

      token = path_token(path, "/docx/") ->
        {:ok, %{kind: "docx", token: token, input: raw}}

      token = path_token(path, "/wiki/") ->
        {:ok, %{kind: "wiki", token: token, input: raw}}

      path_token(path, "/doc/") || path_token(path, "/docs/") ->
        {:error,
         "legacy #{region.product} documents (/doc/) are not supported; open the document and upgrade it to a new-version document"}

      path_token(path, "/base/") ->
        {:error,
         "this link is a #{region.product} Base, not a document; read it with #{region.provider}.get_base, #{region.provider}.list_base_fields and #{region.provider}.list_base_records"}

      path_token(path, "/sheets/") ->
        {:error,
         "this link is a #{region.product} spreadsheet, not a document; read it with #{region.provider}.get_sheet and #{region.provider}.get_sheet_range"}

      true ->
        {:error,
         "unsupported #{region.product} link #{inspect(raw)}; pass a /docx/ or /wiki/ link"}
    end
  end

  def document_host?(host, region) do
    domain_host?(host, region.document_domain) or
      (region.provider == "feishu" and domain_host?(host, "larkoffice.com"))
  end

  defp opposite_document_host?(host, region) do
    domain_host?(host, region.opposite_document_domain) or
      (region.provider == "lark" and domain_host?(host, "larkoffice.com"))
  end

  defp domain_host?(host, domain),
    do: host == domain or String.ends_with?(host, "." <> domain)

  # The token right after a marker at the start of the path: a marker found
  # deeper in the path, as in a share link, names nothing.
  defp path_token(path, marker) do
    if String.starts_with?(path, marker) do
      path
      |> binary_part(byte_size(marker), byte_size(path) - byte_size(marker))
      |> String.split("/", parts: 2)
      |> List.first()
      |> str()
      |> case do
        "" -> nil
        token -> token
      end
    end
  end

  def resolve(_connect, %{kind: "docx", token: token}, _region),
    do: {:ok, %{kind: "docx", obj_token: token, perm_token: token, perm_type: "docx", node: nil}}

  def resolve(connect, %{kind: "wiki", token: token}, region) do
    with {:ok, data} <-
           region.api.get(connect, "/wiki/v2/spaces/get_node", %{token: token, obj_type: "wiki"}) do
      node = data["node"] || %{}

      case {str(node["obj_type"]), str(node["obj_token"])} do
        {"docx", obj_token} when obj_token != "" ->
          {:ok,
           %{
             kind: "wiki",
             obj_token: obj_token,
             perm_token: blank_default(node["node_token"], token),
             perm_type: "wiki",
             node: Map.take(node, ~w(space_id node_token obj_token obj_type title))
           }}

        {"", _} ->
          {:error, "#{region.product} wiki node lookup returned no document"}

        {"bitable", _} ->
          {:error,
           "this wiki node is a Base, not a document; read it with #{region.provider}.get_base, #{region.provider}.list_base_fields and #{region.provider}.list_base_records"}

        {"sheet", _} ->
          {:error,
           "this wiki node is a spreadsheet, not a document; read it with #{region.provider}.get_sheet and #{region.provider}.get_sheet_range"}

        {other, _} ->
          {:error, "this wiki node is a #{other}, not a document; only Docx pages are supported"}
      end
    end
  end

  defp ref(params, region), do: parse_ref(params["doc"], params["doc_type"], region)

  # An access request also names a spreadsheet or a Base, by its own link or
  # by a bare token with doc_type. The platform applies by the object's type:
  # sheet or bitable. A wiki node that holds one is asked for by its node.
  defp access_ref(params, region) do
    raw = str(params["doc"])
    type = str(params["doc_type"])
    uri = URI.parse(raw)

    path =
      if document_host?(String.downcase(uri.host || ""), region), do: uri.path || "", else: ""

    cond do
      type in ~w(sheet bitable) and raw =~ ~r/^[A-Za-z0-9_-]{8,64}$/ ->
        {:ok, %{kind: type, token: raw, input: raw}}

      token = path_token(path, "/sheets/") ->
        {:ok, %{kind: "sheet", token: token, input: raw}}

      token = path_token(path, "/base/") ->
        {:ok, %{kind: "bitable", token: token, input: raw}}

      true ->
        ref(params, region)
    end
  end

  defp document_summary(target) do
    %{"document_id" => target.obj_token}
    |> maybe_put("wiki_node", target.node)
  end

  defp deletable(%{kind: "docx"}, _region), do: :ok

  defp deletable(_ref, region),
    do:
      {:error,
       "deleting a wiki page is not supported here; delete it in the #{region.product} wiki or pass the Docx token of a document outside the wiki"}

  # ---------------------------------------------------------------------------
  # fetch
  # ---------------------------------------------------------------------------

  defp export_option("simple"),
    do: %{
      "export_block_id" => false,
      "export_style_attrs" => false,
      "export_cite_extra_data" => false
    }

  defp export_option("with-ids"), do: %{"export_block_id" => true}

  defp export_option("full"),
    do: %{
      "export_block_id" => true,
      "export_style_attrs" => true,
      "export_cite_extra_data" => true
    }

  defp read_option(params) do
    with {:ok, scope} <- enum(params, "scope", @fetch_scopes, "full") do
      cond do
        scope == "full" ->
          {:ok, nil}

        scope == "section" and str(params["start_block_id"]) == "" ->
          {:error, "scope=section requires start_block_id"}

        scope == "keyword" and str(params["keyword"]) == "" ->
          {:error, "scope=keyword requires keyword"}

        scope == "range" and str(params["start_block_id"]) == "" and
            str(params["end_block_id"]) == "" ->
          {:error, "scope=range requires start_block_id or end_block_id"}

        true ->
          {:ok,
           %{"read_mode" => scope}
           |> maybe_put("start_block_id", blank_nil(params["start_block_id"]))
           |> maybe_put("end_block_id", blank_nil(params["end_block_id"]))
           |> maybe_put("keyword", blank_nil(params["keyword"]))
           |> maybe_put("context_before", count_param(params["context_before"]))
           |> maybe_put("context_after", count_param(params["context_after"]))
           |> maybe_put("max_depth", depth_param(params["max_depth"]))}
      end
    end
  end

  defp fetch_result(agent_id, ref, format, data, region) do
    document = data["document"] || %{}
    content = if is_binary(document["content"]), do: document["content"], else: ""

    base =
      %{
        "document_id" => blank_default(document["document_id"], ref.token),
        "revision_id" => document["revision_id"],
        "format" => format,
        "reference_map" => document["reference_map"] || %{},
        "tips" => str(document["tips"])
      }

    if byte_size(content) <= @inline_content_bytes do
      {:ok, Map.put(base, "content", content)}
    else
      path = content_path(ref.token, document["revision_id"], format, region)

      case AgentWorkspace.write(agent_id, path, content) do
        {:ok, _} ->
          {:ok,
           base
           |> Map.put("content", String.slice(content, 0, @content_head_chars))
           |> Map.put("truncated", true)
           |> Map.put("vfs_path", path)
           |> Map.put("file_name", Path.basename(path))
           |> Map.put(
             "mime_type",
             if(format == "xml", do: "application/xml", else: "text/markdown")
           )
           |> Map.put("size", byte_size(content))
           |> Map.put(
             "guidance",
             "The document is larger than one tool result. The full content is at vfs_path; read it with fs.read_file, or fetch a smaller scope (outline, section, range, keyword)."
           )}

        {:error, reason} ->
          {:error,
           "could not stage the #{region.product} document in the agent workspace: #{inspect(reason)}"}
      end
    end
  end

  defp content_path(token, revision_id, format, region) do
    extension = if format == "xml", do: "xml", else: "md"
    revision = revision_id |> to_string() |> String.replace(~r/[^0-9]/, "")
    suffix = if revision == "", do: "", else: "-r" <> revision

    "/#{region.provider}/docs/#{String.replace(token, ~r/[^A-Za-z0-9_-]/, "_")}#{suffix}.#{extension}"
  end

  # ---------------------------------------------------------------------------
  # create
  # ---------------------------------------------------------------------------

  defp create_content(params) do
    title = str(params["title"])
    content = if is_binary(params["content"]), do: params["content"], else: ""

    cond do
      title == "" and String.trim(content) == "" ->
        {:error, "create_doc requires title or content"}

      title == "" ->
        {:ok, content}

      String.trim(content) == "" ->
        {:ok, "<title>" <> xml_escape(title) <> "</title>"}

      true ->
        {:ok, "<title>" <> xml_escape(title) <> "</title>\n" <> content}
    end
  end

  defp parent(params, region) do
    raw = str(params["parent"])
    path = if String.contains?(raw, "://"), do: URI.parse(raw).path || "", else: nil

    cond do
      raw == "" ->
        {:ok, nil}

      path && path_token(path, "/wiki/") ->
        {:ok, %{token: path_token(path, "/wiki/"), type: "wiki"}}

      path && path_token(path, "/drive/folder/") ->
        {:ok, %{token: path_token(path, "/drive/folder/"), type: "folder"}}

      path ->
        {:error,
         "parent must be a #{region.product} folder (/drive/folder/) or wiki (/wiki/) link"}

      str(params["parent_type"]) in ["folder", "wiki"] ->
        {:ok, %{token: raw, type: str(params["parent_type"])}}

      true ->
        {:error, "parent_type must be folder or wiki when parent is a bare token"}
    end
  end

  defp share_target(params) do
    chat_id = str(params["share_chat_id"])
    user_id = str(params["share_user_id"])

    with {:ok, perm} <- enum(params, "share_perm", @perms, "edit") do
      cond do
        chat_id != "" and user_id != "" ->
          {:error, "pass either share_chat_id or share_user_id, not both"}

        chat_id != "" ->
          {:ok, {{"openchat", "chat", chat_id}, perm}}

        user_id != "" ->
          {:ok, {{"openid", "user", user_id}, perm}}

        true ->
          {:ok, nil}
      end
    end
  end

  defp operation_succeeded(data, action, region) do
    if str(data["result"]) |> String.downcase() == "failed" do
      details =
        [str(data["tips"]) | Enum.map(List.wrap(data["warnings"]), &str/1)]
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("; ")

      {:error,
       "#{region.product} document #{action} failed" <>
         if(details == "", do: "", else: ": " <> details)}
    else
      :ok
    end
  end

  defp await_create_task(connect, data, region),
    do: await_create_task(connect, data, @create_task_polls, region)

  defp await_create_task(_connect, %{"task" => %{} = task}, 0, region),
    do:
      {:error,
       "#{region.product} document creation is still processing (task #{str(task["task_id"])}); the document may appear later. Do not create it again."}

  defp await_create_task(connect, %{"task" => %{} = task} = data, polls_left, region) do
    case String.downcase(str(task["status"])) do
      "succeeded" ->
        case Jason.decode(str(get_in(task, ["result", "create_document"]))) do
          {:ok, %{} = created} -> {:ok, created}
          _ -> {:error, "#{region.product} document creation finished without a document"}
        end

      status when status in ["failed", "expired"] ->
        {:error,
         "#{region.product} document creation failed: " <>
           blank_default(get_in(task, ["failure", "message"]), status)}

      _processing ->
        SystemsClock.sleep(@create_task_poll_ms)

        case region.api.get(connect, "/docs_ai/v1/async_tasks/#{segment(task["task_id"])}") do
          {:ok, polled} -> await_create_task(connect, polled, polls_left - 1, region)
          {:error, _reason} -> await_create_task(connect, data, polls_left - 1, region)
        end
    end
  end

  defp await_create_task(_connect, data, _polls_left, _region), do: {:ok, data}

  defp created_document_id(data, region) do
    case str(get_in(data, ["document", "document_id"])) do
      "" -> {:error, "#{region.product} document creation returned no document_id"}
      document_id -> {:ok, document_id}
    end
  end

  # The new document must never be readable by more people than its share
  # target. If its link cannot be confirmed closed, it is removed again.
  defp close_created_link(connect, document_id, share, result, region) do
    case set_link_share(connect, document_id, "docx", "closed", region) do
      {:ok, _} ->
        {:ok, maybe_share_created(connect, document_id, share, result, region)}

      {:error, reason} ->
        rollback =
          case region.api.delete(connect, "/drive/v1/files/#{segment(document_id)}?type=docx") do
            {:ok, _} ->
              "the new document was deleted again"

            {:error, error} ->
              "deleting the new document also failed (#{error}); delete #{result["url"]} by hand"
          end

        {:error,
         "#{region.product} document was created but its link sharing could not be set to closed (#{reason}); #{rollback}"}
    end
  end

  defp maybe_share_created(_connect, _document_id, nil, result, _region),
    do: Map.put(result, "shared_with", nil)

  defp maybe_share_created(connect, document_id, {member, perm}, result, region) do
    {_member_type, kind, member_id} = member

    case add_member(connect, document_id, "docx", member, perm, region) do
      {:ok, _} ->
        Map.put(result, "shared_with", %{
          "member_type" => kind,
          "member_id" => member_id,
          "perm" => perm
        })

      {:error, reason} ->
        result
        |> Map.put("shared_with", nil)
        |> Map.put(
          "share_error",
          "The document was created but not shared: #{reason} Share it with #{region.provider}.share_doc; do not create it again."
        )
    end
  end

  # ---------------------------------------------------------------------------
  # update
  # ---------------------------------------------------------------------------

  defp update_body(params) do
    with {:ok, command} <- enum(params, "command", @update_commands, nil),
         {:ok, format} <- enum(params, "format", @formats, "markdown"),
         :ok <- update_arguments(command, params) do
      {command, block_id} =
        if command == "append",
          do: {"block_insert_after", "-1"},
          else: {command, str(params["block_id"])}

      {:ok,
       %{"format" => format, "command" => command}
       |> maybe_put("content", if(is_binary(params["content"]), do: params["content"]))
       |> maybe_put("pattern", if(is_binary(params["pattern"]), do: blank_nil(params["pattern"])))
       |> maybe_put("block_id", blank_nil(block_id))
       |> maybe_put("start_block_id", blank_nil(params["start_block_id"]))
       |> maybe_put("end_block_id", blank_nil(params["end_block_id"]))
       |> maybe_put("src_block_ids", src_block_ids(params["src_block_ids"]))
       |> maybe_put("revision_id", positive(params["revision_id"]))}
    end
  end

  defp update_arguments(command, params) do
    block? = str(params["block_id"]) != ""
    range? = str(params["start_block_id"]) != "" or str(params["end_block_id"]) != ""
    full_range? = str(params["start_block_id"]) != "" and str(params["end_block_id"]) != ""
    content? = is_binary(params["content"]) and params["content"] != ""

    cond do
      command in @content_commands and command != "str_replace" and not content? ->
        {:error, "command #{command} requires content"}

      command == "str_replace" and str(params["pattern"]) == "" ->
        {:error, "command str_replace requires pattern"}

      command == "str_replace" and not is_binary(params["content"]) ->
        {:error, "command str_replace requires content; pass an empty string to delete the text"}

      command in ["block_replace", "block_delete"] and block? and range? ->
        {:error, "pass either block_id or start_block_id with end_block_id, not both"}

      command in ["block_replace", "block_delete"] and range? and not full_range? ->
        {:error, "start_block_id and end_block_id must be passed together"}

      command in ["block_replace", "block_delete"] and not block? and not range? ->
        {:error, "command #{command} requires block_id or start_block_id with end_block_id"}

      command not in ["block_replace", "block_delete"] and range? ->
        {:error,
         "start_block_id and end_block_id are only valid with block_replace or block_delete"}

      command in ["block_insert_after", "block_copy_insert_after", "block_move_after"] and
          not block? ->
        {:error, "command #{command} requires block_id"}

      command in ["block_copy_insert_after", "block_move_after"] and
          src_block_ids(params["src_block_ids"]) == nil ->
        {:error, "command #{command} requires src_block_ids"}

      command in ["block_delete", "block_move_after"] and content? ->
        {:error, "command #{command} does not take content"}

      true ->
        :ok
    end
  end

  defp src_block_ids(ids) when is_list(ids) do
    case ids |> Enum.map(&str/1) |> Enum.reject(&(&1 == "")) do
      [] -> nil
      ids -> Enum.join(ids, ",")
    end
  end

  defp src_block_ids(ids), do: blank_nil(ids)

  # ---------------------------------------------------------------------------
  # media insert
  # ---------------------------------------------------------------------------

  defp media_type(params) do
    case str(params["media_type"]) do
      type when type in ["image", "file"] ->
        {:ok, type}

      "" ->
        extension = params["path"] |> str() |> Path.extname() |> String.downcase()

        if extension in ~w(.png .jpg .jpeg .gif .webp .bmp),
          do: {:ok, "image"},
          else: {:ok, "file"}

      _other ->
        {:error, "media_type must be image or file"}
    end
  end

  defp read_upload(agent_id, path) do
    case AgentWorkspace.read_stream(agent_id, str(path)) do
      {:ok, stream, size, filename} when is_integer(size) and size >= 0 and is_binary(filename) ->
        {:ok,
         %{
           stream: stream,
           size: size,
           filename: blank_default(filename, Path.basename(str(path)))
         }}

      {:error, :not_found} ->
        {:error, "file not found in agent VFS: #{str(path)}"}

      {:error, reason} when is_binary(reason) ->
        {:error, reason}

      _ ->
        {:error, "file not found in agent VFS: #{str(path)}"}
    end
  end

  defp validate_media_size(0, region),
    do: {:error, "#{region.product} does not allow empty uploads"}

  defp validate_media_size(size, region) when size > @max_media_upload_bytes,
    do: {:error, "#{region.product} document media uploads are limited to 20 MB here"}

  defp validate_media_size(_size, _region), do: :ok

  # The official flow: an empty image or file block at the end of the
  # document, the upload bound to that block, then the block pointed at the
  # upload. A failure after the placeholder exists removes it again.
  defp insert_media(connect, document_id, media_type, upload, params, region) do
    doc = segment(document_id)

    with {:ok, root} <- region.api.get(connect, "/docx/v1/documents/#{doc}/blocks/#{doc}"),
         index = length(List.wrap(get_in(root, ["block", "children"]))),
         {:ok, created} <-
           region.api.post(connect, "/docx/v1/documents/#{doc}/blocks/#{doc}/children", %{
             "children" => [placeholder_block(media_type)],
             "index" => index
           }),
         {:ok, block_id, target_block_id} <- created_media_block(created, media_type, region) do
      rollback = fn reason ->
        rollback_note =
          case region.api.delete(
                 connect,
                 "/docx/v1/documents/#{doc}/blocks/#{doc}/children/batch_delete",
                 %{"start_index" => index, "end_index" => index + 1}
               ) do
            {:ok, _} ->
              "the empty placeholder block was removed"

            {:error, error} ->
              "removing the empty placeholder block #{block_id} also failed (#{error})"
          end

        {:error, "#{reason}; #{rollback_note}"}
      end

      case region.api.upload_doc_media(
             connect,
             upload.filename,
             upload.stream,
             upload.size,
             if(media_type == "image", do: "docx_image", else: "docx_file"),
             target_block_id,
             document_id
           ) do
        {:ok, file_token} ->
          case region.api.patch(connect, "/docx/v1/documents/#{doc}/blocks/batch_update", %{
                 "requests" => [bind_request(media_type, target_block_id, file_token, params)]
               }) do
            {:ok, _} ->
              {:ok,
               %{
                 "document_id" => document_id,
                 "block_id" => block_id,
                 "file_token" => file_token,
                 "media_type" => media_type
               }}

            {:error, reason} ->
              rollback.(
                "#{region.product} accepted the upload but could not attach it: #{reason}"
              )
          end

        {:error, reason} ->
          rollback.("#{region.product} document media upload failed: #{reason}")
      end
    end
  end

  defp placeholder_block("image"), do: %{"block_type" => 27, "image" => %{}}
  defp placeholder_block("file"), do: %{"block_type" => 23, "file" => %{}}

  # A file block is wrapped: the created block owns a nested child that both
  # receives the upload and is replaced.
  defp created_media_block(created, media_type, region) do
    case List.wrap(created["children"]) do
      [%{"block_id" => block_id} = child | _] when is_binary(block_id) and block_id != "" ->
        nested =
          case {media_type, List.wrap(child["children"])} do
            {"file", [nested | _]} when is_binary(nested) and nested != "" -> nested
            _ -> block_id
          end

        {:ok, block_id, nested}

      _ ->
        {:error, "#{region.product} did not return the new media block"}
    end
  end

  defp bind_request("image", block_id, file_token, params) do
    %{
      "block_id" => block_id,
      "replace_image" =>
        %{"token" => file_token}
        |> maybe_put(
          "caption",
          if(str(params["caption"]) != "", do: %{"content" => str(params["caption"])})
        )
    }
  end

  defp bind_request("file", block_id, file_token, _params),
    do: %{"block_id" => block_id, "replace_file" => %{"token" => file_token}}

  # ---------------------------------------------------------------------------
  # permissions
  # ---------------------------------------------------------------------------

  defp public_setting(connect, target, region) do
    with {:ok, data} <-
           region.api.get(
             connect,
             "/drive/v2/permissions/#{segment(target.perm_token)}/public",
             %{
               type: target.perm_type
             }
           ) do
      case data["permission_public"] do
        %{} = public -> {:ok, public}
        _ -> {:error, "#{region.product} permission setting response missing permission_public"}
      end
    end
  end

  defp members(connect, target, region) do
    with {:ok, data} <-
           region.api.get(
             connect,
             "/drive/v1/permissions/#{segment(target.perm_token)}/members",
             %{
               type: target.perm_type,
               fields: "name,type"
             }
           ) do
      {:ok, List.wrap(data["items"])}
    end
  end

  defp member(params) do
    kind = str(params["member_type"])
    member_id = str(params["member_id"])

    case Map.fetch(@member_types, kind) do
      {:ok, {member_type, kind}} when member_id != "" -> {:ok, {member_type, kind, member_id}}
      {:ok, _} -> {:error, "member_id is required"}
      :error -> {:error, "member_type must be chat, user, or department"}
    end
  end

  # Lark requires a person's token to add a department. An app may still
  # share with a chat or a person.
  defp shareable({"opendepartmentid", _kind, _id}, %{provider: "lark"}),
    do:
      {:error,
       "Lark does not let an app share a document with a department. Share it with a chat or with people, or ask a person to add the department in Lark."}

  defp shareable(_member, _region), do: :ok

  defp add_member(connect, token, type, {member_type, kind, member_id}, perm, region) do
    query =
      if region.provider == "lark",
        do: %{"type" => type},
        else: %{"type" => type, "need_notification" => "false"}

    region.api.post(
      connect,
      "/drive/v1/permissions/#{segment(token)}/members?" <>
        URI.encode_query(query),
      %{"member_type" => member_type, "member_id" => member_id, "perm" => perm, "type" => kind}
    )
  end

  defp set_link_share(connect, token, type, entity, region) do
    region.api.patch(
      connect,
      "/drive/v2/permissions/#{segment(token)}/public?" <> URI.encode_query(%{"type" => type}),
      %{"link_share_entity" => entity}
    )
  end

  # ---------------------------------------------------------------------------
  # params
  # ---------------------------------------------------------------------------

  defp enum(params, key, allowed, default) do
    case str(params[key]) do
      "" when is_nil(default) ->
        {:error, "#{key} is required; use one of #{Enum.join(allowed, ", ")}"}

      "" ->
        {:ok, default}

      value ->
        if value in allowed,
          do: {:ok, value},
          else: {:error, "#{key} must be one of #{Enum.join(allowed, ", ")}"}
    end
  end

  defp require_param(params, key) do
    if str(params[key]) == "", do: {:error, "#{key} is required"}, else: :ok
  end

  defp page(data, key) do
    %{
      key => List.wrap(data["items"]),
      "has_more" => data["has_more"] == true,
      "next_page_token" => str(data["page_token"])
    }
  end

  defp page_token(params) do
    case params["page_token"] do
      nil -> {:ok, nil}
      token when is_binary(token) and token != "" -> {:ok, String.trim(token)}
      _ -> {:error, "page_token must be a nonblank string when provided"}
    end
  end

  defp page_size(params) do
    (params["page_size"] || @max_page_size)
    |> int_or(@max_page_size)
    |> min(@max_page_size)
    |> max(1)
  end

  defp positive(value) do
    case int_or(value, 0) do
      n when n > 0 -> n
      _ -> nil
    end
  end

  defp count_param(value) do
    case int_or(value, 0) do
      n when n > 0 -> Integer.to_string(n)
      _ -> nil
    end
  end

  defp depth_param(nil), do: nil

  defp depth_param(value) do
    case int_or(value, -2) do
      n when n >= 0 -> Integer.to_string(n)
      _ -> nil
    end
  end

  defp bool_param(value) when value in [true, "true"], do: true
  defp bool_param(value) when value in [false, "false"], do: false
  defp bool_param(_value), do: nil

  defp as_person(%{"user_access_token" => token}, _region) when is_binary(token) and token != "",
    do: :ok

  defp as_person(_connect, region),
    do:
      {:error,
       "#{region.product} takes an access request only from a person: pass account, the signed-in account of the person who asked (#{region.provider}.list_accounts)"}

  # Feishu's refusals of an access request (official CLI, `drive
  # +apply-permission`). The generic texts of these codes speak of the app.
  defp access_request_error(reason, region) do
    cond do
      String.contains?(reason, "error 1063006 ") ->
        "#{region.product} API error 1063006: this person has asked for this document 5 times today, #{region.product}'s daily limit. Do not ask again today."

      String.contains?(reason, "error 1063007 ") ->
        "#{region.product} API error 1063007: this document takes no access request. The person may have the access already, or the document refuses requests; ask the owner directly."

      String.contains?(reason, "error 1063002 ") ->
        "#{region.product} API error 1063002: the tenant or the document does not let this person ask for access. Ask the owner directly."

      true ->
        reason
    end
  end

  defp blank_nil(value) do
    case str(value) do
      "" -> nil
      value -> value
    end
  end

  defp blank_default(value, default) do
    case str(value) do
      "" -> default
      value -> value
    end
  end

  # Feishu renders comment text as markup; angle brackets stay literal.
  defp comment_text(text),
    do: text |> to_string() |> String.replace("<", "&lt;") |> String.replace(">", "&gt;")

  defp xml_escape(value) do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  defp segment(value), do: value |> str() |> URI.encode_www_form()
end
