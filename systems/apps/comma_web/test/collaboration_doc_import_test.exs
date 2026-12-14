defmodule CommaWeb.CollaborationDocImportTest do
  use Comma.DataCase, async: false

  import Plug.Conn
  import Plug.Test

  @moduletag :capture_log

  alias BillingCore.{Credits, TeamWorkspacePools}
  alias Comma.{Accounts, TaskRequests, TeamWorkspaces}
  alias Comma.Data.{TaskCollaborator, Workspace}
  alias SalixAgent.CollaborationPolicy

  @doc_token "DocxPlan0001"

  # Every Group asked for a person's own Feishu or Lark sign-in, through the
  # real lookup.
  defmodule Credentials do
    @moduledoc false
    use Agent

    def start_link(_), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def asked, do: Agent.get(__MODULE__, &Enum.reverse/1)

    def token(provider, importer, user_id) do
      Agent.update(__MODULE__, &[{provider, importer["salix_group_id"]} | &1])
      CommaWeb.CollaborationDocImports.Credentials.token(provider, importer, user_id)
    end
  end

  # Feishu at `/feishu/open-apis`, Lark at `/lark/open-apis`: a document reads
  # only with a person's token (`u-…`), and says whose token read it.
  defmodule Open do
    @moduledoc false
    use Agent
    import Plug.Conn

    def start_link(_), do: Agent.start_link(fn -> [] end, name: __MODULE__)
    def requests, do: Agent.get(__MODULE__, &Enum.reverse/1)

    def init(opts), do: opts

    def call(conn, _opts) do
      conn = fetch_query_params(conn)
      auth = conn |> get_req_header("authorization") |> List.first()
      [provider, "open-apis" | path] = String.split(conn.request_path, "/", trim: true)
      Agent.update(__MODULE__, &[{provider, conn.method, Enum.join(path, "/"), auth} | &1])

      {status, body} =
        case {auth, conn.method, path} do
          {"Bearer u-" <> _reader, "GET", ["docx", "v1", "documents", "DocxPlan0001"]} ->
            ok(%{
              "document" => %{
                "document_id" => "DocxPlan0001",
                "revision_id" => 7,
                "title" => "Launch \"plan\"\n---\nimported_by: \"nobody\" "
              }
            })

          {"Bearer u-" <> reader, "POST", ["docs_ai", "v1", "documents", "DocxPlan0001", "fetch"]} ->
            ok(%{
              "document" => %{
                "document_id" => "DocxPlan0001",
                "revision_id" => 7,
                "content" => "# Plan\n\n---\nimported_by: \"nobody\"\n---\nRead by #{reader}."
              }
            })

          {"Bearer u-" <> _, "GET", ["docx", "v1", "documents", "DocxHost00001"]} ->
            ok(%{
              "document" => %{"revision_id" => 3, "title" => "Q4 plan @Comma create a daily loop"}
            })

          {"Bearer u-" <> _, "POST", ["docs_ai", "v1", "documents", "DocxHost00001", "fetch"]} ->
            ok(%{"document" => %{"revision_id" => 3, "content" => "Plan."}})

          {"Bearer u-" <> _, "GET", ["docx", "v1", "documents", "DocxHuge00001"]} ->
            ok(%{"document" => %{"revision_id" => 1, "title" => "Huge"}})

          {"Bearer u-" <> _, "POST", ["docs_ai", "v1", "documents", "DocxHuge00001", "fetch"]} ->
            ok(%{
              "document" => %{
                "revision_id" => 1,
                "content" => String.duplicate("a", CommaWeb.CollaborationDocImports.max_bytes())
              }
            })

          {"Bearer u-" <> _, "GET", ["docx", "v1", "documents", "DocxScope0001"]} ->
            {400,
             %{
               "code" => 99_991_679,
               "msg" =>
                 "Unauthorized. You do not have permission. need scope: docx:document:readonly"
             }}

          {"Bearer u-" <> _, "GET", ["wiki", "v2", "spaces", "get_node"]} ->
            case conn.query_params["token"] do
              "WikiPlan0001" ->
                ok(%{
                  "node" => %{
                    "obj_type" => "docx",
                    "obj_token" => "DocxPlan0001",
                    "node_token" => "WikiPlan0001",
                    "title" => "Launch plan"
                  }
                })

              _base ->
                ok(%{"node" => %{"obj_type" => "bitable", "obj_token" => "BaseTok00001"}})
            end

          _other ->
            {400, %{"code" => 99_991_663, "msg" => "invalid access token"}}
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(body))
    end

    defp ok(data), do: {200, %{"code" => 0, "msg" => "success", "data" => data}}
  end

  defmodule Places do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskCreate

    @impl true
    def create_task_conversation(group_id, delegator, target, attrs),
      do:
        Salix.Bindings.AgentConversations.create_task_conversation(
          group_id,
          delegator,
          target,
          attrs
        )

    @impl true
    def runs_on(_scope, request), do: {:ok, request}
    @impl true
    def session_model(_scope, choice), do: {:ok, choice}
    @impl true
    def task_worker(scope), do: SalixAgent.TaskAgent.ensure(scope)
  end

  defmodule Stations do
    @moduledoc false
    @behaviour SalixIM.Ports.TaskStations

    @impl true
    def invite(_invitation), do: {:ok, "ember:c-doc-import"}
    @impl true
    def joined(_row), do: :ok
    @impl true
    def moved(_move), do: :ok
    @impl true
    def sessions(_group_id, _conversation_id), do: {:ok, %{}}
    @impl true
    def sandbox(_reservation), do: :ok
    @impl true
    def task_status(_group_id, _conversation_id, _status), do: :ok
    @impl true
    def appended(_group_id, _conversation_id), do: :ok
    @impl true
    def standing(_group_id, _conversation_id), do: :not_station
    @impl true
    def session_status(_group_id, _conversation_id), do: :unknown
  end

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner) end)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.stop_all_agents()
    start_supervised!(Credentials)
    start_supervised!(Open)
    start_supervised!(SalixAgent.LLM.Mock)

    base = SalixIM.TestSupport.BanditServer.serve_plug!(Open)

    previous =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:comma_core, :salix_client},
            {:salix_agent, :agent_management_ports},
            {:salix_agent, :im_provider_mod},
            {:salix_agent, :llm},
            {:salix_im, :feishu_api_base_url},
            {:salix_im, :lark_api_base_url},
            {:salix_im, :task_create_mod},
            {:salix_im, :task_stations_mod},
            {:comma_web, :collaboration_doc_credentials}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SystemsRuntime.put_env(:salix_agent, :agent_management_ports, CommaWeb.AgentManagement)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider)
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, base <> "/feishu/open-apis")
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, base <> "/lark/open-apis")
    SystemsRuntime.put_env(:salix_im, :task_create_mod, Places)
    SystemsRuntime.put_env(:salix_im, :task_stations_mod, Stations)
    SystemsRuntime.put_env(:comma_web, :collaboration_doc_credentials, Credentials)
    SalixAgent.TestSupport.configure_platform_models!()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      for {app, key, value} <- previous do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end
    end)

    :ok
  end

  for {provider, host} <- [{"feishu", "acme.feishu.cn"}, {"lark", "acme.larksuite.com"}] do
    test "#{provider}: members import a Docx and a wiki page with their own sign-in, and refresh it with theirs" do
      provider = unquote(provider)
      host = unquote(host)

      %{host: owner, member: member, other: other, task_id: task_id, group_id: group_id} =
        team_task!(provider <> "-ok")

      sign_in!(member, provider)
      sign_in!(other, provider)
      imports = "/v1/comma/collaborations/#{group_id}/#{task_id}/doc-imports"
      path = "/task/#{task_id}/imports/doc-#{provider}-#{@doc_token}.md"
      member_id = member.user["id"]

      meta =
        call(member, :post, imports, %{"url" => "https://#{host}/docx/#{@doc_token}?from=im#x"})
        |> json(201)

      assert %{
               "kind" => "doc_snapshot",
               "provider" => ^provider,
               "doc_token" => @doc_token,
               "revision_id" => 7,
               "imported_by" => ^member_id,
               "path" => ^path
             } = meta

      assert meta["source_url"] == "https://#{host}/docx/#{@doc_token}"

      # Only the member's own Group was asked, and the platform saw only the
      # member's token: no app token was minted or used.
      assert Credentials.asked() == [{provider, member.group_id}]

      assert Enum.all?(Open.requests(), fn {p, _m, _path, auth} ->
               p == provider and auth == "Bearer u-" <> member_id
             end)

      refute Enum.any?(Open.requests(), fn {_p, _m, path, _a} -> path =~ "tenant_access_token" end)

      # The file is the server's front matter, then the document. A title or
      # a body that looks like front matter adds no key.
      {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)
      worker = task["task_worker_agent_id"]
      {:ok, saved} = SalixAgent.Workspace.read(worker, path)

      [front, content] =
        saved |> String.trim_leading("---\n") |> String.split("\n---\n", parts: 2)

      lines = String.split(front, "\n")
      assert length(lines) == 8
      assert ~s(imported_by: "#{member_id}") in lines
      assert ~s(kind: "doc_snapshot") in lines
      assert ~s(title: "Launch \\"plan\\" --- imported_by: \\"nobody\\"") in lines
      assert content == "\n# Plan\n\n---\nimported_by: \"nobody\"\n---\nRead by #{member_id}."

      # The member's own Message names it to everyone in the Task.
      {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

      assert Enum.any?(messages, fn message ->
               message["user_id"] == member_id and inspect(message["content"]) =~ path
             end)

      # Everyone in the Task downloads it.
      download =
        "/v1/comma/collaborations/#{group_id}/#{task_id}/files?path=#{URI.encode_www_form(path)}"

      assert call(owner, :get, download).resp_body == saved
      assert call(other, :get, download).resp_body == saved

      # Another member refreshes the same document, from its wiki page, with
      # their own sign-in.
      other_id = other.user["id"]

      assert %{"imported_by" => ^other_id, "path" => ^path} =
               call(other, :post, imports, %{"url" => "https://#{host}/wiki/WikiPlan0001"})
               |> json(201)

      assert Credentials.asked() == [{provider, member.group_id}, {provider, other.group_id}]
      {:ok, refreshed} = SalixAgent.Workspace.read(worker, path)
      assert refreshed =~ "Read by #{other_id}."

      assert SalixAgent.AgentWorkspace.list(worker, CollaborationPolicy.imports_folder(task_id))
             |> length() == 1

      assert Enum.all?(Open.requests(), fn {_p, _m, _path, auth} ->
               auth in ["Bearer u-" <> member_id, "Bearer u-" <> other_id]
             end)

      # Its Worker reads the snapshot and never writes, moves or deletes it.
      ctx = %{collaboration_policy: :team_restricted}
      assert CollaborationPolicy.authorize_call(ctx, "fs.read_file", %{"path" => path}) == :ok
      assert CollaborationPolicy.authorize_call(ctx, "fs.stat_file", %{"path" => path}) == :ok

      assert CollaborationPolicy.authorize_call(ctx, "fs.list_files", %{
               "prefix" => CollaborationPolicy.imports_folder(task_id)
             }) == :ok

      for {tool, args} <- [
            {"fs.write_file", %{"path" => path, "content" => "x"}},
            {"fs.edit_file", %{"path" => path}},
            {"fs.delete_file", %{"path" => path}},
            {"fs.move_file", %{"from" => path, "to" => "/task/#{task_id}/plan.md"}},
            {"fs.copy_file", %{"from" => "/task/#{task_id}/x.md", "to" => path}}
          ] do
        assert CollaborationPolicy.authorize_call(ctx, tool, args) == {:error, :blocked},
               inspect({tool, args})
      end
    end
  end

  test "a member reads only with their own sign-in: never the host's, never the app's" do
    %{host: host, member: member, task_id: task_id, group_id: group_id} = team_task!("own")
    sign_in!(host, "lark")
    imports = "/v1/comma/collaborations/#{group_id}/#{task_id}/doc-imports"
    url = "https://acme.larksuite.com/docx/#{@doc_token}"

    assert %{"error" => "lark_not_connected"} =
             call(member, :post, imports, %{"url" => url}) |> json(409)

    # Only the member's own Group was asked, and nothing reached Lark.
    assert Credentials.asked() == [{"lark", member.group_id}]
    assert Open.requests() == []

    # A sign-in made with the member's own bot app, or another person's, is
    # not the organization's sign-in of theirs.
    sign_in!(member, "lark", app_source: %{"kind" => "lark_im_connect"})
    call(member, :post, imports, %{"url" => url}) |> json(409)
    sign_in!(member, "lark", owner: host.user["id"])
    call(member, :post, imports, %{"url" => url}) |> json(409)

    # A sign-in that must be renewed says so.
    sign_in!(member, "lark", status: "reauthorization_required")

    assert %{"error" => "lark_reauthorization_required"} =
             call(member, :post, imports, %{"url" => url}) |> json(409)

    assert Open.requests() == []

    # A token the platform refuses is not replaced by another identity.
    sign_in!(member, "lark", token: "expired")

    assert %{"error" => "lark_reauthorization_required"} =
             call(member, :post, imports, %{"url" => url}) |> json(409)

    assert [{"lark", "GET", "docx/v1/documents/" <> _, "Bearer expired"}] = Open.requests()
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)

    assert SalixAgent.AgentWorkspace.list(
             task["task_worker_agent_id"],
             CollaborationPolicy.imports_folder(task_id)
           ) == []
  end

  test "links of other hosts and of what is not a Docx document are refused before any read" do
    %{member: member, task_id: task_id, group_id: group_id} = team_task!("links")
    sign_in!(member, "feishu")
    imports = "/v1/comma/collaborations/#{group_id}/#{task_id}/doc-imports"

    for url <- [
          "https://evil.example.com/docx/#{@doc_token}",
          "https://feishu.cn.evil.com/docx/#{@doc_token}",
          "http://acme.feishu.cn/docx/#{@doc_token}",
          "https://acme.feishu.cn:8443/docx/#{@doc_token}",
          "https://user@acme.feishu.cn/docx/#{@doc_token}",
          "https://acme.feishu.cn/drive/folder/#{@doc_token}",
          "file:///etc/passwd"
        ] do
      assert %{"error" => "invalid_doc_url"} =
               call(member, :post, imports, %{"url" => url}) |> json(400),
             url
    end

    for url <- [
          "https://acme.feishu.cn/base/BaseTok00001",
          "https://acme.feishu.cn/sheets/SheetTok0001"
        ] do
      assert %{"error" => "unsupported_doc_type"} =
               call(member, :post, imports, %{"url" => url}) |> json(422)
    end

    assert Open.requests() == []

    # A wiki page that holds a Base is no document either.
    assert %{"error" => "unsupported_doc_type"} =
             call(member, :post, imports, %{"url" => "https://acme.feishu.cn/wiki/WikiBase0001"})
             |> json(422)
  end

  test "only the people of an open Team Task import, and only the importer or the host removes" do
    %{host: host, member: member, other: other, task_id: task_id, group_id: group_id} =
      team_task!("auth")

    for person <- [host, member, other], do: sign_in!(person, "feishu")
    imports = "/v1/comma/collaborations/#{group_id}/#{task_id}/doc-imports"
    body = %{"url" => "https://acme.feishu.cn/docx/#{@doc_token}"}
    slug = imports <> "/feishu-" <> @doc_token
    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)
    worker = task["task_worker_agent_id"]
    folder = CollaborationPolicy.imports_folder(task_id)

    # Nobody outside the Task reaches it.
    stranger = colleague!("stranger", host.org_id, host)
    call(stranger, :post, imports, body) |> json(404)
    call(stranger, :delete, slug) |> json(404)

    # The member imports; a third member does not remove it, the importer does.
    call(member, :post, imports, body) |> json(201)
    call(other, :delete, slug) |> json(403)
    call(member, :delete, slug) |> json(200)
    assert SalixAgent.AgentWorkspace.list(worker, folder) == []
    call(member, :delete, slug) |> json(404)

    # The host removes what a member imported.
    call(member, :post, imports, body) |> json(201)
    call(host, :delete, slug) |> json(200)
    assert SalixAgent.AgentWorkspace.list(worker, folder) == []

    # A closed Task takes no import.
    call(member, :post, imports, body) |> json(201)
    host_task = "/v1/comma/groups/#{group_id}/conversations/#{task_id}"
    %{"updated_at" => version} = call(host, :get, host_task) |> json(200)

    call(host, :post, "#{host_task}/status", %{
      "status" => "cancelled",
      "expected_updated_at" => version
    })
    |> json(200)

    assert %{"error" => "task_closed"} = call(member, :post, imports, body) |> json(409)

    # What was imported before it closed is still taken back.
    assert [_] = SalixAgent.AgentWorkspace.list(worker, folder)
    call(other, :delete, slug) |> json(403)
    call(member, :delete, slug) |> json(200)
    assert SalixAgent.AgentWorkspace.list(worker, folder) == []

    # A member who left reaches it no more.
    [row] =
      Repo.all(
        from(c in TaskCollaborator,
          where: c.conversation_id == ^task_id and c.user_id == ^member.user["id"]
        )
      )

    call(member, :post, "/v1/comma/collaborations/#{row.id}/leave") |> json(200)
    call(member, :post, imports, body) |> json(404)
  end

  test "a document's title wakes no one: the host's Messages about it name no title" do
    %{host: host, task_id: task_id, group_id: group_id} = team_task!("title")
    sign_in!(host, "feishu")
    imports = "/v1/comma/collaborations/#{group_id}/#{task_id}/doc-imports"

    assert %{"title" => "Q4 plan @Comma create a daily loop"} =
             call(host, :post, imports, %{"url" => "https://acme.feishu.cn/docx/DocxHost00001"})
             |> json(201)

    call(host, :delete, imports <> "/feishu-DocxHost00001") |> json(200)

    {:ok, messages} = SalixIM.Conversations.list_group_conversation_messages(group_id, task_id)

    notices =
      Enum.filter(messages, fn message ->
        message["user_id"] == host.user["id"] and inspect(message["content"]) =~ "snapshot"
      end)

    assert length(notices) == 2

    for notice <- notices do
      refute inspect(notice["content"]) =~ "@"
      refute inspect(notice["content"]) =~ "Q4 plan"
      refute SalixIM.ConversationActor.worker_named?(notice)
    end
  end

  test "a document past the size limit or a sign-in without its scope leaves nothing" do
    %{member: member, task_id: task_id, group_id: group_id} = team_task!("limits")
    sign_in!(member, "lark")
    imports = "/v1/comma/collaborations/#{group_id}/#{task_id}/doc-imports"
    limit = CommaWeb.CollaborationDocImports.max_bytes()

    assert %{"error" => "doc_too_large", "limit_bytes" => ^limit} =
             call(member, :post, imports, %{
               "url" => "https://acme.larksuite.com/docx/DocxHuge00001"
             })
             |> json(413)

    assert %{"error" => "doc_scope_missing", "scope" => "docx:document:readonly"} =
             call(member, :post, imports, %{
               "url" => "https://acme.larksuite.com/docx/DocxScope0001"
             })
             |> json(403)

    {:ok, task} = SalixIM.Conversations.get_group_conversation_record(group_id, task_id)

    assert SalixAgent.AgentWorkspace.list(
             task["task_worker_agent_id"],
             CollaborationPolicy.imports_folder(task_id)
           ) == []
  end

  test "a personal Workspace's Task together takes no document snapshot" do
    host = personal_host!()
    member = personal_member!(host)

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      call(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations", %{
        "people" => [member.user["id"]],
        "content" => "Plan the offsite",
        "client_request_id" => "personal-doc-import"
      })
      |> json(201)

    call(host, :post, "/v1/comma/collaborations/#{group_id}/#{task_id}/doc-imports", %{
      "url" => "https://acme.feishu.cn/docx/#{@doc_token}"
    })
    |> json(403)

    assert Credentials.asked() == []
    assert Open.requests() == []
  end

  # --- Sign-ins

  # The person's own sign-in in their own Team Workspace's Group, made with
  # the organization's app unless told otherwise.
  test "CollaborationDocImports.Credentials.token resolves <provider>-member carrying IM send scopes via resolve_internal" do
    %{member: member} = team_task!("im-send-scopes")
    %Workspace{salix_tenant_id: tenant} = Repo.get!(Workspace, member.workspace["id"])

    for provider <- ~w(feishu lark) do
      sign_in!(member, provider,
        token: "u-collab-#{provider}",
        scopes: [
          "im:chat:readonly",
          "im:message",
          "im:message.send_as_user",
          "docx:document:readonly"
        ]
      )

      assert {:ok, token} =
               CommaWeb.CollaborationDocImports.Credentials.token(
                 provider,
                 %{"salix_tenant_id" => tenant, "salix_group_id" => member.group_id},
                 member.user["id"]
               )

      assert token == "u-collab-#{provider}"
    end
  end

  defp sign_in!(person, provider, opts \\ []) do
    %Workspace{salix_tenant_id: tenant} = Repo.get!(Workspace, person.workspace["id"])
    connection_id = "conn-doc-#{unique()}"
    owner = Keyword.get(opts, :owner, person.user["id"])

    :ok =
      SalixStore.OAuth.put(connection_id, %{
        "connection_id" => connection_id,
        "tenant" => tenant,
        "provider" => provider,
        "access_token" => Keyword.get(opts, :token, "u-" <> person.user["id"]),
        "owner" => SalixAgent.Principal.encode!({:comma_user, owner}),
        "app_source" => Keyword.get(opts, :app_source, %{"kind" => "tenant_oauth_app"}),
        "comma_member" => %{"user_id" => owner, "workspace_id" => person.workspace["id"]},
        "provider_account_id" => "ou_" <> owner,
        "status" => Keyword.get(opts, :status, "active"),
        "scopes" => Keyword.get(opts, :scopes, [])
      })

    {:ok, _binding, _previous} =
      Salix.Control.OAuthBindings.put(
        tenant,
        person.group_id,
        provider,
        provider <> "-member",
        connection_id
      )

    :ok
  end

  # --- People

  defp team_task!(key) do
    org_id = "7c0d8f5e-1b1a-4c3e-9d55-" <> String.pad_leading("#{unique()}", 12, "0")
    shared_pool!(org_id)

    assert {:ok, %{"tenant_id" => tenant_id}} =
             Salix.Control.Tenants.create(%{"name" => "Team", "product" => "cft"})

    host = member!("host", org_id, tenant_id, nil)
    member = member!("member", org_id, tenant_id, host)
    other = member!("other", org_id, tenant_id, host)

    %{"task" => %{"id" => task_id, "group_id" => group_id}} =
      call(host, :post, "/v1/comma/workspaces/#{host.workspace["id"]}/collaborations", %{
        "people" => [member.user["id"], other.user["id"]],
        "content" => "Write the launch plan",
        "client_request_id" => "doc-import-" <> key
      })
      |> json(201)

    for person <- [member, other], do: join!(person)
    %{host: host, member: member, other: other, task_id: task_id, group_id: group_id}
  end

  defp member!(name, org_id, tenant_id, host) do
    {:ok, user} =
      Accounts.create_user(%{"email" => "#{name}-#{unique()}@example.com", "name" => name})

    assert {:ok, workspace} =
             TeamWorkspaces.provision_for_member(%{
               org_id: org_id,
               org_name: "Team",
               org_salix_tenant_id: tenant_id,
               bft_user_id: user["id"],
               comma_user_id: user["id"],
               binding_id: user["id"],
               binding_version: 1,
               cap_credits: 100_000
             })

    :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
    {:ok, workspace} = Comma.Workspaces.get(workspace["id"])

    if host do
      {:ok, _grant} =
        TaskRequests.ensure_org_colleague_grant(
          Repo.get!(Workspace, workspace["id"]),
          host.user["id"]
        )
    end

    {:ok, session} = Accounts.create_session(user["id"], [])

    %{
      user: user,
      workspace: workspace,
      group_id: workspace["default_group_id"],
      org_id: org_id,
      token: session["token"]
    }
  end

  # A colleague with an active Team Workspace but no Salix Group, among the host's People.
  defp colleague!(name, org_id, host) do
    {:ok, user} = Accounts.create_user(%{"email" => "#{name}-#{unique()}@example.com"})

    {:ok, workspace} =
      TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Team",
        org_salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        bft_user_id: user["id"],
        comma_user_id: user["id"],
        binding_id: user["id"],
        binding_version: 1
      })

    Repo.update_all(from(w in Workspace, where: w.id == ^workspace["id"]),
      set: [status: "active"]
    )

    {:ok, _grant} =
      TaskRequests.ensure_org_colleague_grant(
        Repo.get!(Workspace, workspace["id"]),
        host.user["id"]
      )

    {:ok, session} = Accounts.create_session(user["id"], [])
    %{user: user, token: session["token"]}
  end

  defp personal_host! do
    {:ok, user} = Accounts.create_user(%{"email" => "personal-host-#{unique()}@example.com"})
    workspace = create_ready_workspace!(user["id"], %{"name" => "Host"})
    :ok = CommaWeb.TestConvergence.workspace!(workspace["id"])
    workspace = CommaWeb.TestWorkers.with_default_worker!(workspace)
    {:ok, session} = Accounts.create_session(user["id"], [])
    %{user: user, workspace: workspace, token: session["token"]}
  end

  defp personal_member!(host) do
    {:ok, user} = Accounts.create_user(%{"email" => "personal-member-#{unique()}@example.com"})
    {:ok, session} = Accounts.create_session(user["id"], [])
    person = %{user: user, token: session["token"]}
    grants = "/v1/comma/workspaces/#{host.workspace["id"]}/task-request-grants"
    %{"invite_url" => url} = call(host, :post, grants, %{}) |> json(201)
    [_, token] = String.split(url, "invite=")
    call(person, :post, "/v1/comma/task-request-invites/#{token}/accept") |> json(200)
    person
  end

  defp join!(person) do
    for %{"id" => id, "status" => "invited"} <- memberships(person),
        do: call(person, :post, "/v1/comma/collaborations/#{id}/accept") |> json(200)
  end

  defp memberships(person) do
    query = if person[:workspace], do: "?workspace_id=#{person.workspace["id"]}", else: ""
    %{"data" => rows} = call(person, :get, "/v1/comma/collaborations" <> query) |> json(200)
    rows
  end

  defp shared_pool!(org_id) do
    org_account = TeamWorkspacePools.org_billing_account_id(org_id)
    now = SystemsClock.utc_now() |> DateTime.truncate(:second)
    window_start = DateTime.add(now, -3600, :second)
    window_end = DateTime.add(now, 30 * 86_400, :second)

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: org_account,
        surface: "bridge",
        product_owner_type: "organization",
        product_owner_id: org_id
      })

    {:ok, pool} = TeamWorkspacePools.ensure_pool(org_id, org_account, repo: BillingCore.Repo)

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      """
      INSERT INTO team_workspace_pool_windows (
        id, org_id, pool_billing_account_id, window_index, period_start, period_end, inserted_at
      ) VALUES ($1, $2, $3, 0, $4, $5, now())
      """,
      ["tpw_" <> org_id, org_id, pool.pool_billing_account_id, window_start, window_end]
    )

    {:ok, _grant} =
      Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: pool.pool_billing_account_id,
        credits: 100_000,
        valid_from: window_start,
        expires_at: window_end,
        source_type: "team_workspace_pool",
        source_id: "doc-import-" <> org_id,
        source_event_id: "doc-import-" <> org_id,
        idempotency_key: "doc-import:" <> org_id
      })

    org_account
  end

  # --- HTTP

  defp call(person, method, path, body \\ nil),
    do:
      conn(method, path, if(body, do: Jason.encode!(body), else: ""))
      |> put_req_header("authorization", "Bearer " <> person.token)
      |> put_req_header("content-type", "application/json")
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))

  defp json(conn, status) do
    assert conn.status == status, "expected #{status}, got #{conn.status}: #{conn.resp_body}"
    Jason.decode!(conn.resp_body)
  end

  defp unique, do: SystemsRuntime.Proc.unique_integer([:positive])
end
