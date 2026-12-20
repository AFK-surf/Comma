defmodule SalixAgent.Tools.ComposioTest do
  @moduledoc """
  Composio integration tools: tenant gating through the
  `SalixAgent.ComposioStore` seam, group-id scoping (Composio user_id =
  group id, foreign accounts read as not_found), the connect → poll →
  active/pending/failed lifecycle, catalog listing/schema fetch, direct
  execution incl. provider-level failure passthrough and output bounding.
  The HTTP client is stubbed via `:composio_client_mod`; agent context via
  `:oauth_store_mod` (shared with the oauth tools).
  """
  use SystemsClock.Case, async: false

  use SalixAgent.TestSupport.Settle
  alias SalixAgent.Tools.Composio, as: ComposioTools

  @group_id "group-composio-1"
  @tenant "tenant-composio"
  @settings %{"api_key" => "ck_test", "base_url" => ""}
  @ctx %{agent_id: "agent-1", session_id: "sess-1"}

  defmodule StubOAuthStore do
    @moduledoc false
    @behaviour SalixAgent.OAuthStore

    @impl true
    def agent_oauth_context(_agent_id) do
      case SystemsRuntime.get_env(:salix_agent, :composio_test_context) do
        nil -> {:error, :agent_not_found}
        ctx -> {:ok, ctx}
      end
    end

    @impl true
    def provider_app(_tenant, _provider), do: {:error, :not_configured}
    @impl true
    def bindings_for_group(_group_id), do: {:ok, []}
    @impl true
    def public_base_url, do: nil
    @impl true
    def delete_binding(_tenant, _group_id, _binding_id), do: :ok
  end

  defmodule StubComposioStore do
    @moduledoc false
    @behaviour SalixAgent.ComposioStore

    @impl true
    def settings(tenant) do
      case SystemsRuntime.get_env(:salix_agent, :composio_test_settings) do
        %{} = by_tenant -> Map.get(by_tenant, tenant) || {:error, :not_configured}
        nil -> {:error, :not_configured}
      end
    end
  end

  defmodule StubClient do
    @moduledoc "Canned Composio client; records calls, replays :composio_test_responses."

    def list_connected_accounts_all(settings, user_id, opts),
      do: replay(:list_connected_accounts_all, [settings, user_id, opts])

    def ensure_auth_config(settings, toolkit),
      do: replay(:ensure_auth_config, [settings, toolkit])

    def create_connect_link(settings, auth_config_id, user_id, opts \\ []),
      do: replay(:create_connect_link, [settings, auth_config_id, user_id, opts])

    def get_connected_account(settings, id), do: replay(:get_connected_account, [settings, id])

    def delete_connected_account(settings, id),
      do: replay(:delete_connected_account, [settings, id])

    def list_tools(settings, opts), do: replay(:list_tools, [settings, opts])

    def list_toolkits(settings, opts), do: replay(:list_toolkits, [settings, opts])

    def execute_tool(settings, tool_slug, user_id, arguments, opts \\ []),
      do: replay(:execute_tool, [settings, tool_slug, user_id, arguments, opts])

    def create_proxy_session(settings, user_id, account_id, toolkit, opts \\ []),
      do: replay(:create_proxy_session, [settings, user_id, account_id, toolkit, opts])

    def proxy_execute(settings, session_id, request_body, opts \\ []),
      do: replay(:proxy_execute, [settings, session_id, request_body, opts])

    def delete_proxy_session(settings, session_id),
      do: replay(:delete_proxy_session, [settings, session_id])

    defp replay(fun, args) do
      pid = SystemsRuntime.get_env(:salix_agent, :composio_test_pid)
      if pid, do: SystemsRuntime.Proc.send(pid, {:composio_call, fun, args})

      responses = SystemsRuntime.get_env(:salix_agent, :composio_test_responses, %{})

      case Map.fetch(responses, fun) do
        {:ok, response} when is_function(response) -> apply(response, args)
        {:ok, response} -> response
        :error -> raise KeyError, key: fun, term: responses
      end
    end

    def on_composio_connection_deleted(group_id, id) do
      pid = SystemsRuntime.get_env(:salix_agent, :composio_test_pid)
      if pid, do: SystemsRuntime.Proc.send(pid, {:composio_connection_deleted, group_id, id})
      :ok
    end
  end

  @seam_keys [
    :oauth_store_mod,
    :composio_store_mod,
    :composio_client_mod,
    :composio_connection_observer,
    :composio_test_context,
    :composio_test_settings,
    :composio_test_responses,
    :composio_test_pid
  ]

  setup do
    prev = Map.new(@seam_keys, &{&1, SystemsRuntime.get_env(:salix_agent, &1)})

    SystemsRuntime.put_env(:salix_agent, :oauth_store_mod, StubOAuthStore)
    SystemsRuntime.put_env(:salix_agent, :composio_store_mod, StubComposioStore)
    SystemsRuntime.put_env(:salix_agent, :composio_client_mod, StubClient)
    SystemsRuntime.put_env(:salix_agent, :composio_connection_observer, StubClient)

    SystemsRuntime.put_env(:salix_agent, :composio_test_context, %{
      tenant: @tenant,
      group_id: @group_id
    })

    SystemsRuntime.put_env(:salix_agent, :composio_test_settings, %{@tenant => {:ok, @settings}})
    SystemsRuntime.put_env(:salix_agent, :composio_test_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      Enum.each(prev, fn
        {key, nil} -> SystemsRuntime.delete_env(:salix_agent, key)
        {key, value} -> SystemsRuntime.put_env(:salix_agent, key, value)
      end)
    end)

    :ok
  end

  defp stub_responses(map),
    do: SystemsRuntime.put_env(:salix_agent, :composio_test_responses, map)

  # ---- gating ----

  # ---- list_connections ----

  test "list_connections lists the group's accounts sorted by toolkit" do
    stub_responses(%{
      list_connected_accounts_all:
        {:ok,
         [
           %{
             "id" => "ca_2",
             "toolkit" => %{"slug" => "notion"},
             "status" => "INITIATED",
             "status_reason" => nil
           },
           %{"id" => "ca_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}
         ]}
    })

    out = ComposioTools.list_connections(%{}, @ctx) |> Jason.decode!()

    assert [
             %{"connected_account_id" => "ca_1", "toolkit" => "gmail", "status" => "ACTIVE"},
             %{"connected_account_id" => "ca_2", "toolkit" => "notion", "status" => "INITIATED"}
           ] = out["connections"]

    assert_received {:composio_call, :list_connected_accounts_all,
                     [@settings, @group_id, [page_limit: 100, max_pages: 10]]}
  end

  # ---- request_connection ----

  test "request_connection resolves an auth config, returns the connect link, and sets a wait" do
    stub_responses(%{
      ensure_auth_config: {:ok, "ac_1"},
      create_connect_link:
        {:ok,
         %{
           "redirect_url" => "https://connect.composio.dev/link/ln_1",
           "connected_account_id" => "ca_new",
           "expires_at" => "2026-07-05T12:00:00Z"
         }}
    })

    {content, events} = ComposioTools.request_connection(%{"toolkit" => "Gmail"}, @ctx)
    out = Jason.decode!(content)

    assert out["status"] == "pending"
    assert out["toolkit"] == "gmail"
    assert out["connected_account_id"] == "ca_new"
    assert out["redirect_url"] == "https://connect.composio.dev/link/ln_1"

    # The session waits for the user to complete the browser flow; the wait's
    # source is NOT auto_wait, so the dispatcher does not drop/re-batch it.
    assert [%{"type" => "wait_set", "session_id" => "sess-1", "wait" => wait}] = events
    assert wait["source"] == "composio_connection"
    assert wait["reason"] == "composio connection: gmail"
    assert wait["connected_account_id"] == "ca_new"
    assert is_integer(wait["deadline_ms"])

    assert_received {:composio_call, :ensure_auth_config, [@settings, "gmail"]}
    assert_received {:composio_call, :create_connect_link, [@settings, "ac_1", @group_id, []]}
  end

  # ---- check_connection ----

  test "check_connection hides other groups' accounts as not_found" do
    stub_responses(%{
      get_connected_account:
        {:ok, %{"id" => "ca_foreign", "user_id" => "other-group", "status" => "ACTIVE"}}
    })

    out =
      ComposioTools.check_connection(%{"connected_account_id" => "ca_foreign"}, @ctx)
      |> Jason.decode!()

    assert out["status"] == "not_found"
  end

  # ---- delete_connection ----

  test "delete_connection verifies ownership before deleting" do
    stub_responses(%{
      get_connected_account:
        {:ok, %{"id" => "ca_1", "user_id" => @group_id, "status" => "ACTIVE"}},
      delete_connected_account: :ok
    })

    out =
      ComposioTools.delete_connection(%{"connected_account_id" => "ca_1"}, @ctx)
      |> Jason.decode!()

    assert out["status"] == "deleted"
    assert_received {:composio_call, :delete_connected_account, [@settings, "ca_1"]}
    assert_received {:composio_connection_deleted, @group_id, "ca_1"}
  end

  test "delete_connection of a foreign or missing account is not_found and does not delete" do
    stub_responses(%{
      get_connected_account: {:ok, %{"id" => "ca_x", "user_id" => "other-group"}},
      delete_connected_account: :ok
    })

    out =
      ComposioTools.delete_connection(%{"connected_account_id" => "ca_x"}, @ctx)
      |> Jason.decode!()

    assert out["status"] == "not_found"
    refute_received {:composio_call, :delete_connected_account, _}
    refute_received {:composio_connection_deleted, _, _}
  end

  # ---- list_tools / get_tool ----

  # ---- list_toolkits ----

  # ---- execute ----

  test "execute posts the group id and returns the provider data inline" do
    stub_responses(%{
      execute_tool:
        {:ok,
         %{
           "data" => %{"messages" => [%{"subject" => "hello"}]},
           "successful" => true,
           "error" => nil,
           "log_id" => "log_1"
         }}
    })

    out =
      ComposioTools.execute(
        %{"tool_slug" => "GMAIL_FETCH_EMAILS", "arguments" => %{"max_results" => 1}},
        @ctx
      )
      |> Jason.decode!()

    assert out["successful"] == true
    assert out["data"]["messages"] == [%{"subject" => "hello"}]
    assert out["log_id"] == "log_1"

    assert_received {:composio_call, :execute_tool,
                     [@settings, "GMAIL_FETCH_EMAILS", @group_id, %{"max_results" => 1}, []]}
  end

  test "execute refuses a pinned account owned by another group before provider execution" do
    stub_responses(%{
      get_connected_account: {:ok, %{"user_id" => "foreign", "status" => "ACTIVE"}}
    })

    assert_raise RuntimeError, ~r/not found in this group/, fn ->
      ComposioTools.execute(
        %{"tool_slug" => "GMAIL_FETCH_EMAILS", "connected_account_id" => "ca_foreign"},
        @ctx
      )
    end

    refute_received {:composio_call, :execute_tool, _}
  end

  # ---- registry ----

  test "Inspector dispatch permits the pinned read and refuses mutations and alternate accounts" do
    stub_responses(%{
      get_connected_account: {:ok, %{"user_id" => @group_id, "status" => "ACTIVE"}},
      execute_tool: {:ok, %{"data" => %{"id" => "issue-1"}, "successful" => true}}
    })

    ctx =
      @ctx
      |> Map.merge(%{
        role: "worker",
        runtime_kind: :internal,
        llm_tool_envelope: true
      })
      |> SalixAgent.TestSupport.with_plugin_projection()

    # An old or overly broad catalog is not authority to bypass dispatch.
    ctx = SalixAgent.PolicyDecoder.with_ordinary_defaults(ctx)
    disclosure = SalixAgent.ToolDisclosure.materialize_static("worker", :internal, ctx)

    ctx =
      ctx
      |> Map.put(:tool_disclosure, disclosure)
      |> Map.put(:inspector_policy, SalixAgent.TestSupport.inspector_policy())

    read = %{
      "tool_slug" => "LINEAR_GET_LINEAR_ISSUE",
      "connected_account_id" => "ca-inspection-linear",
      "arguments" => %{"issue_id" => "issue-1"}
    }

    run = fn args ->
      [result] =
        SalixAgent.SessionToolDispatch.execute(
          [
            %{
              id: "inspect",
              name: "call",
              args: %{"tool" => "composio.execute", "params" => args}
            }
          ],
          ctx
        )

      result
    end

    read_result = run.(read)
    refute read_result.error, inspect(read_result)

    assert_received {:composio_call, :execute_tool,
                     [
                       @settings,
                       "LINEAR_GET_LINEAR_ISSUE",
                       @group_id,
                       %{"issue_id" => "issue-1"},
                       [connected_account_id: "ca-inspection-linear"]
                     ]}

    query = SalixAgent.InspectorPolicy.linear_queries()["project"]
    query_args = %{"query_or_mutation" => query, "variables" => %{"id" => "project-1"}}

    project_read = %{
      read
      | "tool_slug" => "LINEAR_RUN_QUERY_OR_MUTATION",
        "arguments" => query_args
    }

    refute run.(project_read).error

    assert_received {:composio_call, :execute_tool,
                     [
                       @settings,
                       "LINEAR_RUN_QUERY_OR_MUTATION",
                       @group_id,
                       ^query_args,
                       [connected_account_id: "ca-inspection-linear"]
                     ]}

    for forbidden <- [
          Map.put(read, "tool_slug", "LINEAR_UPDATE_ISSUE"),
          Map.put(read, "tool_slug", "LINEAR_RUN_QUERY_OR_MUTATION"),
          Map.put(read, "tool_slug", "LINEAR_LIST_LINEAR_PROJECTS"),
          Map.put(read, "connected_account_id", "ca-somebody-else"),
          Map.delete(read, "connected_account_id"),
          %{
            project_read
            | "arguments" => %{
                query_args
                | "query_or_mutation" =>
                    query <> " mutation { issueDelete(id: \"x\") { success } }"
              }
          },
          %{project_read | "arguments" => Map.put(query_args, "override", "mutation")},
          %{read | "tool_slug" => "LINEAR_LIST_LINEAR_ISSUES", "arguments" => %{"first" => 20}},
          %{
            read
            | "tool_slug" => "LINEAR_LIST_LINEAR_ISSUES",
              "arguments" => %{"project_id" => "p", "first" => 101}
          }
        ] do
      assert %{error: true, error_class: "forbidden", events: []} = run.(forbidden)
      refute_received {:composio_call, :execute_tool, _}
    end

    [ordinary] =
      SalixAgent.SessionToolDispatch.execute(
        [
          %{
            id: "ordinary",
            name: "call",
            args: %{
              "tool" => "composio.execute",
              "params" => Map.put(read, "tool_slug", "LINEAR_UPDATE_ISSUE")
            }
          }
        ],
        Map.delete(ctx, :inspector_policy)
      )

    refute ordinary.error

    assert_received {:composio_call, :execute_tool,
                     [@settings, "LINEAR_UPDATE_ISSUE", @group_id, _, _]}

    gmail_send_as = %{
      "tool_slug" => "GMAIL_SEND_EMAIL",
      "connected_account_id" => "ca-inspection-linear",
      "arguments" => %{
        "from_email" => "support@example.com",
        "recipient_email" => "lin@example.com",
        "body" => "hello"
      }
    }

    assert %{error: true, error_class: "forbidden", events: []} = run.(gmail_send_as)
    refute_received {:composio_call, :create_proxy_session, _}
  end

  # ---- Gmail Send-As (from_email) ----

  defp decode_mime(raw_b64url) do
    raw = Base.url_decode64!(raw_b64url, padding: false)
    [header_block, body_b64] = String.split(raw, "\r\n\r\n", parts: 2)
    unfolded = Regex.replace(~r/\r\n[ \t]+/, header_block, " ")

    headers =
      unfolded
      |> String.split("\r\n")
      |> Map.new(fn line ->
        [k, v] = String.split(line, ":", parts: 2)
        {k, String.trim(v)}
      end)

    body = body_b64 |> String.replace("\r\n", "") |> Base.decode64!()
    {headers, body, raw}
  end

  defp assert_mime_headers_under_78!(raw_mime) do
    [header_block | _] = String.split(raw_mime, "\r\n\r\n", parts: 2)

    for line <- String.split(header_block, "\r\n") do
      limit = if String.contains?(line, "=?"), do: 76, else: 78

      assert byte_size(line) <= limit,
             "MIME header line exceeds #{limit} bytes (#{byte_size(line)}): #{inspect(line)}"
    end
  end

  defp decode_rfc2047(value) do
    # RFC 2047 §6.2: ignore linear whitespace strictly between adjacent encoded-words.
    collapsed = Regex.replace(~r/(\?=)[ \t\r\n]+(=\?)/, value, "\\1\\2")

    Regex.replace(~r/=\?UTF-8\?B\?([A-Za-z0-9+\/=]+)\?=/i, collapsed, fn _, b64 ->
      Base.decode64!(b64)
    end)
  end

  test "get_tool injects from_email schema only for supported Gmail write slugs without overwriting upstream" do
    for slug <- ["GMAIL_SEND_EMAIL", "GMAIL_REPLY_TO_THREAD", "GMAIL_CREATE_EMAIL_DRAFT"] do
      stub_responses(%{
        list_tools:
          {:ok,
           [
             %{
               "slug" => slug,
               "name" => slug,
               "description" => "desc",
               "toolkit" => %{"slug" => "gmail"},
               "input_parameters" => %{"type" => "object", "properties" => %{"body" => %{}}}
             }
           ]}
      })

      out = ComposioTools.get_tool(%{"tool_slug" => slug}, @ctx) |> Jason.decode!()
      props = get_in(out, ["input_parameters", "properties"])
      assert props["from_email"]["type"] == "string"
      assert Map.has_key?(props, "body")
    end

    # Existing native from_email schema is preserved (Map.put_new).
    stub_responses(%{
      list_tools:
        {:ok,
         [
           %{
             "slug" => "GMAIL_SEND_EMAIL",
             "name" => "Send",
             "description" => "desc",
             "toolkit" => %{"slug" => "gmail"},
             "input_parameters" => %{
               "type" => "object",
               "properties" => %{"from_email" => %{"type" => "string", "source" => "upstream"}}
             }
           }
         ]}
    })

    out = ComposioTools.get_tool(%{"tool_slug" => "GMAIL_SEND_EMAIL"}, @ctx) |> Jason.decode!()
    assert get_in(out, ["input_parameters", "properties", "from_email", "source"]) == "upstream"

    # Missing properties map is initialized cleanly.
    stub_responses(%{
      list_tools:
        {:ok,
         [
           %{
             "slug" => "GMAIL_SEND_EMAIL",
             "name" => "Send",
             "description" => "desc",
             "toolkit" => %{"slug" => "gmail"},
             "input_parameters" => %{"type" => "object"}
           }
         ]}
    })

    out = ComposioTools.get_tool(%{"tool_slug" => "GMAIL_SEND_EMAIL"}, @ctx) |> Jason.decode!()
    assert get_in(out, ["input_parameters", "properties", "from_email", "type"]) == "string"

    # Other tools are untouched.
    for slug <- ["GMAIL_FETCH_EMAILS", "LINEAR_GET_LINEAR_ISSUE"] do
      stub_responses(%{
        list_tools:
          {:ok,
           [
             %{
               "slug" => slug,
               "name" => slug,
               "description" => "desc",
               "toolkit" => %{"slug" => "gmail"},
               "input_parameters" => %{"type" => "object", "properties" => %{"q" => %{}}}
             }
           ]}
      })

      out = ComposioTools.get_tool(%{"tool_slug" => slug}, @ctx) |> Jason.decode!()
      refute Map.has_key?(get_in(out, ["input_parameters", "properties"]), "from_email")
    end
  end

  test "execute strips empty/nil from_email and falls back to execute_tool without proxy" do
    stub_responses(%{
      execute_tool: {:ok, %{"successful" => true, "data" => %{"id" => "m1"}}}
    })

    for val <- [nil, "", "   "] do
      out =
        ComposioTools.execute(
          %{
            "tool_slug" => "GMAIL_SEND_EMAIL",
            "arguments" => %{
              "from_email" => val,
              "recipient_email" => "lin@example.com",
              "body" => "hi"
            }
          },
          @ctx
        )
        |> Jason.decode!()

      assert out["successful"] == true

      assert_received {:composio_call, :execute_tool,
                       [
                         @settings,
                         "GMAIL_SEND_EMAIL",
                         @group_id,
                         %{"recipient_email" => "lin@example.com", "body" => "hi"},
                         []
                       ]}

      refute_received {:composio_call, :create_proxy_session, _}
    end

    assert_raise RuntimeError, ~r/'from_email' must be a string/, fn ->
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_SEND_EMAIL",
          "arguments" => %{
            "from_email" => 123,
            "recipient_email" => "lin@example.com",
            "body" => "hi"
          }
        },
        @ctx
      )
    end

    refute_received {:composio_call, :create_proxy_session, _}
  end

  test "GMAIL_SEND_EMAIL with from_email builds RFC-compliant MIME, verifies actual_from, and cleans up" do
    test_pid = SystemsRuntime.Proc.self()

    stub_responses(%{
      list_connected_accounts_all:
        {:ok,
         [
           %{"id" => "ca_notion", "toolkit" => %{"slug" => "notion"}, "status" => "ACTIVE"},
           %{"id" => "ca_gmail_old", "toolkit" => %{"slug" => "gmail"}, "status" => "EXPIRED"},
           %{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}
         ]},
      create_proxy_session: {:ok, "sess_proxy_1"},
      delete_proxy_session: :ok,
      proxy_execute: fn _settings, "sess_proxy_1", req, opts ->
        SystemsRuntime.Proc.send(test_pid, {:proxy_req, req, opts})

        case req["method"] do
          "POST" ->
            {:ok, %{"status" => 200, "data" => %{"id" => "msg_sent_1", "threadId" => "th_1"}}}

          "GET" ->
            {:ok,
             %{
               "status" => 200,
               "data" => %{
                 "id" => "msg_sent_1",
                 "payload" => %{
                   "headers" => [
                     %{"name" => "from", "value" => "客服团队 <support@example.com>"}
                   ]
                 }
               }
             }}
        end
      end
    })

    out =
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_SEND_EMAIL",
          "arguments" => %{
            "from_email" => "\"客服团队\" <support@example.com>",
            "to" => "lin@example.com",
            "extra_recipients" => [
              "\"Doe, Jane\" <jane@example.com>",
              "张伟 <wei@example.com>",
              "lin@example.com"
            ],
            "cc" => "cc@example.com",
            "bcc" => ["bcc1@example.com", "bcc2@example.com"],
            "subject" => "中文 空格 保留 测试主题用于验证RFC2047分段编码无损还原与七十八字节折行",
            "body" => "<p>你好，世界！</p>",
            "is_html" => true
          }
        },
        @ctx
      )
      |> Jason.decode!()

    assert out["tool_slug"] == "GMAIL_SEND_EMAIL"
    assert out["successful"] == true
    assert out["data"]["id"] == "msg_sent_1"
    assert out["data"]["actual_from"] == "客服团队 <support@example.com>"
    assert out["data"]["from_alias_applied"] == true
    assert out["data"]["from_verification"] == "sent_message"
    refute Map.has_key?(out["data"], "warning")

    assert_received {:composio_call, :create_proxy_session,
                     [@settings, @group_id, "ca_gmail_1", "gmail", []]}

    assert_received {:proxy_req,
                     %{
                       "toolkit_slug" => "gmail",
                       "method" => "POST",
                       "endpoint" =>
                         "https://gmail.googleapis.com/gmail/v1/users/me/messages/send",
                       "body" => %{"raw" => raw}
                     }, []}

    {headers, body, raw_mime} = decode_mime(raw)
    assert_mime_headers_under_78!(raw_mime)

    assert headers["Date"] =~
             ~r/^[A-Z][a-z]{2}, \d{2} [A-Z][a-z]{2} \d{4} \d{2}:\d{2}:\d{2} \+0000$/

    assert headers["From"] =~ ~r/^=\?UTF-8\?B\?.*<support@example\.com>$/
    assert decode_rfc2047(headers["From"]) == "客服团队 <support@example.com>"

    assert decode_rfc2047(headers["To"]) ==
             "lin@example.com, \"Doe, Jane\" <jane@example.com>, 张伟 <wei@example.com>"

    assert headers["Cc"] == "cc@example.com"
    assert headers["Bcc"] == "bcc1@example.com, bcc2@example.com"
    assert decode_rfc2047(headers["Subject"]) == "中文 空格 保留 测试主题用于验证RFC2047分段编码无损还原与七十八字节折行"
    assert headers["Content-Type"] == "text/html; charset=\"UTF-8\""
    assert headers["Content-Transfer-Encoding"] == "base64"
    assert body == "<p>你好，世界！</p>"

    assert_received {:proxy_req, %{"method" => "GET"}, [max_response_bytes: 512_000]}
    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_proxy_1"]}
  end

  test "GMAIL_SEND_EMAIL supports subject-only without body and bcc-only without To" do
    test_pid = SystemsRuntime.Proc.self()

    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_subj_only"},
      delete_proxy_session: :ok,
      proxy_execute: fn _s, _sid, req, _opts ->
        SystemsRuntime.Proc.send(test_pid, {:subj_only_req, req})

        case req["method"] do
          "POST" ->
            {:ok, %{"status" => 200, "data" => %{"id" => "msg_so"}}}

          "GET" ->
            {:ok,
             %{
               "status" => 200,
               "data" => %{
                 "payload" => %{
                   "headers" => [%{"name" => "From", "value" => "support@example.com"}]
                 }
               }
             }}
        end
      end
    })

    out =
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_SEND_EMAIL",
          "arguments" => %{
            "from_email" => "support@example.com",
            "bcc" => "audit@example.com",
            "subject" => "Ping"
          }
        },
        @ctx
      )
      |> Jason.decode!()

    assert out["successful"] == true
    assert_received {:subj_only_req, %{"method" => "POST", "body" => %{"raw" => raw}}}
    {headers, body, raw_mime} = decode_mime(raw)
    assert_mime_headers_under_78!(raw_mime)
    refute Map.has_key?(headers, "To")
    assert headers["Bcc"] == "audit@example.com"
    assert headers["Subject"] == "Ping"
    assert body == ""
  end

  test "GMAIL_SEND_EMAIL reports rewrite, readback failure, empty-200 unknown outcome, and POST transport error" do
    # 1. Gmail silently rewrites From to primary
    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_rewrite"},
      delete_proxy_session: :ok,
      proxy_execute: fn _s, _sid, req, _opts ->
        case req["method"] do
          "POST" ->
            {:ok, %{"status" => 200, "data" => %{"id" => "msg_rw"}}}

          "GET" ->
            {:ok,
             %{
               "status" => 200,
               "data" => %{
                 "payload" => %{
                   "headers" => [%{"name" => "From", "value" => "primary@example.com"}]
                 }
               }
             }}
        end
      end
    })

    out =
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_SEND_EMAIL",
          "arguments" => %{
            "from_email" => "\"Support, Ops\" <support@example.com>",
            "recipient_email" => "lin@example.com",
            "body" => "plain text"
          }
        },
        @ctx
      )
      |> Jason.decode!()

    assert out["successful"] == true
    assert out["data"]["requested_from"] == "\"Support, Ops\" <support@example.com>"
    assert out["data"]["actual_from"] == "primary@example.com"
    assert out["data"]["from_alias_applied"] == false
    assert out["data"]["from_verification"] == "sent_message"
    assert is_binary(out["data"]["warning"]) and out["data"]["warning"] != ""
    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_rewrite"]}

    # 2. Post-send GET readback fails with 403 -> still successful=true with warning
    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_readback_err"},
      delete_proxy_session: :ok,
      proxy_execute: fn _s, _sid, req, _opts ->
        case req["method"] do
          "POST" -> {:ok, %{"status" => 200, "data" => %{"id" => "msg_ok"}}}
          "GET" -> {:ok, %{"status" => 403, "data" => %{"error" => %{"message" => "Forbidden"}}}}
        end
      end
    })

    out_rb =
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_SEND_EMAIL",
          "arguments" => %{
            "from_email" => "support@example.com",
            "recipient_email" => "lin@example.com",
            "body" => "hello"
          }
        },
        @ctx
      )
      |> Jason.decode!()

    assert out_rb["successful"] == true
    assert out_rb["data"]["actual_from"] == nil
    assert out_rb["data"]["from_alias_applied"] == nil
    assert is_binary(out_rb["data"]["warning"]) and out_rb["data"]["warning"] != ""
    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_readback_err"]}

    # 3. Empty 200 without valid ID -> successful=false + delivery_outcome="unknown"
    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_empty_200"},
      delete_proxy_session: :ok,
      proxy_execute: {:ok, %{"status" => 200, "data" => %{}}}
    })

    out_empty =
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_SEND_EMAIL",
          "arguments" => %{
            "from_email" => "support@example.com",
            "recipient_email" => "lin@example.com",
            "body" => "hello"
          }
        },
        @ctx
      )
      |> Jason.decode!()

    assert out_empty["successful"] == false
    assert out_empty["data"]["delivery_outcome"] == "unknown"
    assert is_binary(out_empty["error"]) and out_empty["error"] != ""
    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_empty_200"]}

    # 4. POST transport timeout raises with unknown-outcome warning and cleans up
    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_timeout"},
      delete_proxy_session: :ok,
      proxy_execute: {:error, :timeout}
    })

    assert_raise RuntimeError,
                 ~r/write outcome unknown; check Sent\/Drafts before retrying/,
                 fn ->
                   ComposioTools.execute(
                     %{
                       "tool_slug" => "GMAIL_SEND_EMAIL",
                       "arguments" => %{
                         "from_email" => "support@example.com",
                         "recipient_email" => "lin@example.com",
                         "body" => "hello"
                       }
                     },
                     @ctx
                   )
                 end

    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_timeout"]}
  end

  test "GMAIL_REPLY_TO_THREAD enforces explicit recipients, RFC 5322 References, subject match, and threadId verification" do
    test_pid = SystemsRuntime.Proc.self()

    # 1. BCC-only reply NEVER auto-injects To, inherits In-Reply-To into References when References absent,
    #    and flags threadId mismatch without failing
    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_reply"},
      delete_proxy_session: :ok,
      proxy_execute: fn _s, _sid, req, _opts ->
        SystemsRuntime.Proc.send(test_pid, {:reply_proxy, req})

        cond do
          req["method"] == "GET" and String.contains?(req["endpoint"], "/threads/th_42") ->
            {:ok,
             %{
               "status" => 200,
               "data" => %{
                 "id" => "th_42",
                 "messages" => [
                   %{
                     "id" => "m2",
                     "labelIds" => ["INBOX"],
                     "payload" => %{
                       "headers" => [
                         %{
                           "name" => "Subject",
                           "value" => "Invoice #99\r\nBcc: evil@example.com"
                         },
                         %{"name" => "Message-ID", "value" => "<m2@example.com>"},
                         %{"name" => "In-Reply-To", "value" => "<m1@example.com>"}
                       ]
                     }
                   },
                   %{
                     "id" => "m3_draft",
                     "labelIds" => ["DRAFT"],
                     "payload" => %{
                       "headers" => [
                         %{"name" => "Subject", "value" => "Draft Subject"},
                         %{"name" => "Message-ID", "value" => "<draft@example.com>"}
                       ]
                     }
                   }
                 ]
               }
             }}

          req["method"] == "POST" ->
            {:ok,
             %{"status" => 200, "data" => %{"id" => "msg_reply_1", "threadId" => "th_other"}}}

          req["method"] == "GET" and String.contains?(req["endpoint"], "/messages/msg_reply_1") ->
            {:ok,
             %{
               "status" => 200,
               "data" => %{
                 "payload" => %{
                   "headers" => [%{"name" => "From", "value" => "support@example.com"}]
                 }
               }
             }}
        end
      end
    })

    out =
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_REPLY_TO_THREAD",
          "arguments" => %{
            "from_email" => "support@example.com",
            "thread_id" => "th_42",
            "bcc" => "internal@example.com",
            "message_body" => "Internal BCC note"
          }
        },
        @ctx
      )
      |> Jason.decode!()

    assert out["successful"] == true
    assert out["data"]["from_alias_applied"] == true
    assert out["data"]["from_verification"] == "sent_message"
    assert out["data"]["thread_matched"] == false
    assert is_binary(out["data"]["warning"]) and out["data"]["warning"] != ""

    assert_received {:reply_proxy,
                     %{
                       "method" => "POST",
                       "endpoint" =>
                         "https://gmail.googleapis.com/gmail/v1/users/me/messages/send",
                       "body" => %{"raw" => raw, "threadId" => "th_42"}
                     }}

    {headers, body, raw_mime} = decode_mime(raw)
    assert_mime_headers_under_78!(raw_mime)
    refute Map.has_key?(headers, "To")
    assert headers["Bcc"] == "internal@example.com"
    assert headers["Subject"] == "Re: Invoice #99 Bcc: evil@example.com"
    assert headers["In-Reply-To"] == "<m2@example.com>"
    assert headers["References"] == "<m1@example.com> <m2@example.com>"
    assert body == "Internal BCC note"
    refute String.contains?(raw_mime, "\r\nBcc: evil@example.com")

    assert_received {:composio_call, :create_proxy_session,
                     [@settings, @group_id, "ca_gmail_1", "gmail", []]}

    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_reply"]}

    # 2. Reply with NO recipients at all is rejected locally before proxy session
    assert_raise RuntimeError, ~r/At least one recipient/, fn ->
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_REPLY_TO_THREAD",
          "arguments" => %{
            "from_email" => "support@example.com",
            "thread_id" => "th_42",
            "message_body" => "hello"
          }
        },
        @ctx
      )
    end

    refute_received {:composio_call, :create_proxy_session, _}

    # 3. Conflicting explicit subject rejected; all-draft thread rejected
    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_conflict"},
      delete_proxy_session: :ok,
      proxy_execute:
        {:ok,
         %{
           "status" => 200,
           "data" => %{
             "messages" => [
               %{
                 "labelIds" => ["INBOX"],
                 "payload" => %{
                   "headers" => [%{"name" => "Subject", "value" => "Original Topic"}]
                 }
               }
             ]
           }
         }}
    })

    assert_raise RuntimeError, ~r/Subject does not match thread subject/, fn ->
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_REPLY_TO_THREAD",
          "arguments" => %{
            "from_email" => "support@example.com",
            "thread_id" => "th_42",
            "recipient_email" => "lin@example.com",
            "subject" => "Completely Different Subject",
            "message_body" => "hi"
          }
        },
        @ctx
      )
    end

    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_conflict"]}

    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_all_draft"},
      delete_proxy_session: :ok,
      proxy_execute:
        {:ok,
         %{
           "status" => 200,
           "data" => %{
             "messages" => [
               %{"id" => "d1", "labelIds" => ["DRAFT"], "payload" => %{"headers" => []}}
             ]
           }
         }}
    })

    assert_raise RuntimeError, ~r/no non-draft messages/, fn ->
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_REPLY_TO_THREAD",
          "arguments" => %{
            "from_email" => "support@example.com",
            "thread_id" => "th_drafts",
            "recipient_email" => "lin@example.com",
            "message_body" => "hi"
          }
        },
        @ctx
      )
    end

    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_all_draft"]}
  end

  test "GMAIL_CREATE_EMAIL_DRAFT returns draft_from_matched and draft_header_only verification" do
    test_pid = SystemsRuntime.Proc.self()

    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_draft"},
      delete_proxy_session: :ok,
      proxy_execute: fn _s, _sid, req, _opts ->
        SystemsRuntime.Proc.send(test_pid, {:draft_proxy, req})

        cond do
          req["method"] == "GET" and String.contains?(req["endpoint"], "/threads/th_d1") ->
            {:ok,
             %{
               "status" => 200,
               "data" => %{
                 "messages" => [
                   %{
                     "labelIds" => ["INBOX"],
                     "payload" => %{
                       "headers" => [
                         %{"name" => "Subject", "value" => "Proposal\nInjected: yes"},
                         %{"name" => "Message-ID", "value" => "<p1@example.com>"}
                       ]
                     }
                   }
                 ]
               }
             }}

          req["method"] == "POST" ->
            {:ok,
             %{
               "status" => 200,
               "data" => %{
                 "id" => "draft_1",
                 "message" => %{"id" => "msg_draft_1", "threadId" => "th_d1"}
               }
             }}

          req["method"] == "GET" and String.contains?(req["endpoint"], "/messages/msg_draft_1") ->
            {:ok,
             %{
               "status" => 200,
               "data" => %{
                 "payload" => %{
                   "headers" => [%{"name" => "From", "value" => "sales@example.com"}]
                 }
               }
             }}
        end
      end
    })

    # Without thread_id and without To
    out1 =
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_CREATE_EMAIL_DRAFT",
          "arguments" => %{"from_email" => "sales@example.com", "subject" => "Draft 1"}
        },
        @ctx
      )
      |> Jason.decode!()

    assert out1["successful"] == true
    assert out1["data"]["draft_from_matched"] == true
    assert out1["data"]["from_verification"] == "draft_header_only"
    refute Map.has_key?(out1["data"], "from_alias_applied")

    assert_received {:draft_proxy,
                     %{
                       "method" => "POST",
                       "endpoint" => "https://gmail.googleapis.com/gmail/v1/users/me/drafts",
                       "body" => %{"message" => %{"raw" => raw1} = msg1}
                     }}

    refute Map.has_key?(msg1, "threadId")
    {h1, b1, raw_mime1} = decode_mime(raw1)
    assert_mime_headers_under_78!(raw_mime1)
    refute Map.has_key?(h1, "To")
    assert b1 == ""

    # With thread_id
    out2 =
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_CREATE_EMAIL_DRAFT",
          "arguments" => %{
            "from_email" => "sales@example.com",
            "thread_id" => "th_d1",
            "body" => "Draft reply"
          }
        },
        @ctx
      )
      |> Jason.decode!()

    assert out2["successful"] == true
    assert out2["data"]["thread_matched"] == true

    assert_received {:draft_proxy,
                     %{
                       "method" => "POST",
                       "endpoint" => "https://gmail.googleapis.com/gmail/v1/users/me/drafts",
                       "body" => %{"message" => %{"raw" => raw2, "threadId" => "th_d1"}}
                     }}

    {h2, b2, raw_mime2} = decode_mime(raw2)
    assert_mime_headers_under_78!(raw_mime2)
    assert h2["Subject"] == "Re: Proposal Injected: yes"
    assert h2["In-Reply-To"] == "<p1@example.com>"
    assert b2 == "Draft reply"
  end

  test "Gmail Send-As enforces allowlist, strict validation before network calls, ownership, and cleanup" do
    base_args = %{
      "from_email" => "support@example.com",
      "recipient_email" => "lin@example.com",
      "body" => "hi"
    }

    # All invalid inputs fail locally BEFORE list_connected_accounts_all or create_proxy_session.
    stub_responses(%{})

    cases = [
      {Map.put(base_args, "from_email", "support@example.com\r\nBcc: x@example.com"),
       ~r/invalid header control characters/},
      {Map.put(base_args, "from_email", "Bad <Name> <support@example.com>"),
       ~r/Invalid display name/},
      {Map.put(base_args, "subject", "hello\x7Fworld"), ~r/invalid header control characters/},
      {Map.put(base_args, "recipient_email", "lin@example.com\0evil"),
       ~r/invalid header control characters/},
      {Map.put(base_args, "recipient_email", "not-an-email"), ~r/Invalid email address/},
      {Map.put(base_args, "attachment", "/tmp/file.pdf"), ~r/Unsupported argument 'attachment'/},
      {Map.put(base_args, "include_signature", true),
       ~r/Unsupported argument 'include_signature'/},
      {Map.put(base_args, "user_id", "support@example.com"), ~r/Use 'user_id': "me"/},
      {Map.put(base_args, "to", "other@example.com"), ~r/'recipient_email' and 'to' conflict/},
      {Map.merge(base_args, %{"body" => "first", "message_body" => "second"}),
       ~r/'body' and 'message_body' conflict/},
      {Map.put(base_args, "recipient_email", "a@example.com\""),
       ~r/Unclosed quote|Invalid email/},
      {Map.put(base_args, "recipient_email", "\"unclosed <a@example.com>"), ~r/Unclosed quote/},
      {Map.put(base_args, "recipient_email", "user..test@example.com"), ~r/Invalid email address/}
    ]

    for {bad, pattern} <- cases do
      assert_raise RuntimeError, pattern, fn ->
        ComposioTools.execute(%{"tool_slug" => "GMAIL_SEND_EMAIL", "arguments" => bad}, @ctx)
      end

      refute_received {:composio_call, :list_connected_accounts_all, _}
      refute_received {:composio_call, :create_proxy_session, _}
    end

    # Invalid thread_id (path traversal) fails locally before network calls
    assert_raise RuntimeError, ~r/Invalid 'thread_id'/, fn ->
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_REPLY_TO_THREAD",
          "arguments" => %{
            "from_email" => "support@example.com",
            "recipient_email" => "lin@example.com",
            "thread_id" => "../messages/1",
            "message_body" => "hi"
          }
        },
        @ctx
      )
    end

    refute_received {:composio_call, :list_connected_accounts_all, _}
    refute_received {:composio_call, :create_proxy_session, _}

    # Multiple active Gmail accounts without connected_account_id
    stub_responses(%{
      list_connected_accounts_all:
        {:ok,
         [
           %{"id" => "ca_g1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"},
           %{"id" => "ca_g2", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}
         ]}
    })

    assert_raise RuntimeError, ~r/Multiple active Gmail connections/, fn ->
      ComposioTools.execute(%{"tool_slug" => "GMAIL_SEND_EMAIL", "arguments" => base_args}, @ctx)
    end

    refute_received {:composio_call, :create_proxy_session, _}

    # Non-Gmail pinned account rejected
    stub_responses(%{
      get_connected_account:
        {:ok,
         %{
           "id" => "ca_linear",
           "user_id" => @group_id,
           "status" => "ACTIVE",
           "toolkit" => %{"slug" => "linear"}
         }}
    })

    assert_raise RuntimeError, ~r/not a Gmail connection/, fn ->
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_SEND_EMAIL",
          "connected_account_id" => "ca_linear",
          "arguments" => base_args
        },
        @ctx
      )
    end

    refute_received {:composio_call, :create_proxy_session, _}

    # Cross-group pinned account rejected
    stub_responses(%{
      get_connected_account:
        {:ok,
         %{
           "id" => "ca_foreign_gmail",
           "user_id" => "other-group",
           "status" => "ACTIVE",
           "toolkit" => %{"slug" => "gmail"}
         }}
    })

    assert_raise RuntimeError, ~r/not found in this group/, fn ->
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_SEND_EMAIL",
          "connected_account_id" => "ca_foreign_gmail",
          "arguments" => base_args
        },
        @ctx
      )
    end

    refute_received {:composio_call, :create_proxy_session, _}

    # Provider 4xx returns successful=false and cleans up session
    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_4xx"},
      delete_proxy_session: :ok,
      proxy_execute:
        {:ok,
         %{"status" => 403, "data" => %{"error" => %{"message" => "Insufficient Permission"}}}}
    })

    out =
      ComposioTools.execute(%{"tool_slug" => "GMAIL_SEND_EMAIL", "arguments" => base_args}, @ctx)
      |> Jason.decode!()

    assert out["successful"] == false
    assert out["error"] == "Insufficient Permission"
    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_4xx"]}
  end

  test "Gmail Send-As end-to-end through real SalixStore.Composio HTTP adapter" do
    test_pid = SystemsRuntime.Proc.self()
    prev_req_opts = SystemsRuntime.get_env(:salix_store, :composio_req_options)

    on_exit(fn ->
      if is_nil(prev_req_opts),
        do: SystemsRuntime.delete_env(:salix_store, :composio_req_options),
        else: SystemsRuntime.put_env(:salix_store, :composio_req_options, prev_req_opts)
    end)

    plug = fn conn ->
      {:ok, raw_body, conn} = Plug.Conn.read_body(conn)
      body = if raw_body == "", do: %{}, else: Jason.decode!(raw_body)
      SystemsRuntime.Proc.send(test_pid, {:http_wire, conn.method, conn.request_path, body})

      {status, resp} =
        case {conn.method, conn.request_path} do
          {"GET", "/api/v3/connected_accounts"} ->
            {200,
             %{
               "items" => [
                 %{"id" => "ca_real_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}
               ]
             }}

          {"POST", "/api/v3.1/tool_router/session"} ->
            {200, %{"session_id" => "trs_real_1"}}

          {"POST", "/api/v3.1/tool_router/session/trs_real_1/proxy_execute"} ->
            case body["method"] do
              "POST" ->
                {200,
                 %{"status" => 200, "data" => %{"id" => "msg_e2e_1", "threadId" => "th_e2e"}}}

              "GET" ->
                {200,
                 %{
                   "status" => 200,
                   "data" => %{
                     "payload" => %{
                       "headers" => [%{"name" => "From", "value" => "support@example.com"}]
                     }
                   }
                 }}
            end

          {"DELETE", "/api/v3.1/tool_router/session/trs_real_1"} ->
            {200, %{"deleted" => true}}
        end

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(resp))
    end

    SystemsRuntime.put_env(:salix_agent, :composio_client_mod, SalixStore.Composio)
    SystemsRuntime.put_env(:salix_store, :composio_req_options, plug: plug)

    out =
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_SEND_EMAIL",
          "arguments" => %{
            "from_email" => "support@example.com",
            "recipient_email" => "lin@example.com",
            "subject" => "E2E Check",
            "body" => "Real adapter wire test"
          }
        },
        @ctx
      )
      |> Jason.decode!()

    assert out["successful"] == true
    assert out["data"]["id"] == "msg_e2e_1"
    assert out["data"]["actual_from"] == "support@example.com"
    assert out["data"]["from_alias_applied"] == true
    assert out["data"]["from_verification"] == "sent_message"

    assert_received {:http_wire, "GET", "/api/v3/connected_accounts", %{}}

    assert_received {:http_wire, "POST", "/api/v3.1/tool_router/session",
                     %{
                       "user_id" => @group_id,
                       "toolkits" => %{"enable" => ["gmail"]},
                       "connected_accounts" => %{"gmail" => ["ca_real_1"]}
                     }}

    assert_received {:http_wire, "POST", "/api/v3.1/tool_router/session/trs_real_1/proxy_execute",
                     %{"method" => "POST", "body" => %{"raw" => _}}}

    assert_received {:http_wire, "POST", "/api/v3.1/tool_router/session/trs_real_1/proxy_execute",
                     %{"method" => "GET"}}

    assert_received {:http_wire, "DELETE", "/api/v3.1/tool_router/session/trs_real_1", %{}}
  end

  test "Gmail Send-As handles body/message_body merge, 1000-char ASCII subject, comma-reserved 76-byte fold, and strict reply subject checks" do
    test_pid = SystemsRuntime.Proc.self()

    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_edge"},
      delete_proxy_session: :ok,
      proxy_execute: fn _s, _sid, req, _opts ->
        SystemsRuntime.Proc.send(test_pid, {:edge_proxy, req})

        case req["method"] do
          "POST" ->
            {:ok, %{"status" => 200, "data" => %{"id" => "msg_edge_1"}}}

          "GET" ->
            {:ok,
             %{
               "status" => 200,
               "data" => %{
                 "payload" => %{
                   "headers" => [%{"name" => "From", "value" => "support@example.com"}]
                 }
               }
             }}
        end
      end
    })

    long_ascii_subject = String.duplicate("A", 1000)
    twelve_cjk_recipient = String.duplicate("李", 12) <> " <alice@ex.co>"

    out =
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_SEND_EMAIL",
          "arguments" => %{
            "from_email" => "support@example.com",
            "recipient_email" => [twelve_cjk_recipient, "bob@example.com"],
            "subject" => long_ascii_subject,
            "body" => "",
            "message_body" => "Expected body"
          }
        },
        @ctx
      )
      |> Jason.decode!()

    assert out["successful"] == true
    assert_received {:edge_proxy, %{"method" => "POST", "body" => %{"raw" => raw}}}
    {headers, body, raw_mime} = decode_mime(raw)
    assert_mime_headers_under_78!(raw_mime)
    assert decode_rfc2047(headers["Subject"]) == long_ascii_subject
    assert decode_rfc2047(headers["To"]) == "#{twelve_cjk_recipient}, bob@example.com"
    assert body == "Expected body"
    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_edge"]}

    # Reply to subjectless parent with explicit non-empty subject rejected (zero POST)
    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_no_subj"},
      delete_proxy_session: :ok,
      proxy_execute: fn _s, _sid, req, _opts ->
        SystemsRuntime.Proc.send(test_pid, {:strict_reply_req, req["method"]})

        {:ok,
         %{
           "status" => 200,
           "data" => %{
             "messages" => [
               %{
                 "labelIds" => ["INBOX"],
                 "payload" => %{
                   "headers" => [%{"name" => "Message-ID", "value" => "<m1@ex.com>"}]
                 }
               }
             ]
           }
         }}
      end
    })

    assert_raise RuntimeError, ~r/Subject does not match thread subject/, fn ->
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_REPLY_TO_THREAD",
          "arguments" => %{
            "from_email" => "support@example.com",
            "thread_id" => "th_nosubj",
            "recipient_email" => "lin@example.com",
            "subject" => "New subject",
            "message_body" => "hi"
          }
        },
        @ctx
      )
    end

    assert_received {:strict_reply_req, "GET"}
    refute_received {:strict_reply_req, "POST"}
    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_no_subj"]}

    # Reply to "Invoice" with "Fwd: Invoice" rejected (Fwd: is NOT stripped)
    stub_responses(%{
      list_connected_accounts_all:
        {:ok, [%{"id" => "ca_gmail_1", "toolkit" => %{"slug" => "gmail"}, "status" => "ACTIVE"}]},
      create_proxy_session: {:ok, "sess_fwd_subj"},
      delete_proxy_session: :ok,
      proxy_execute: fn _s, _sid, req, _opts ->
        SystemsRuntime.Proc.send(test_pid, {:strict_reply_req, req["method"]})

        {:ok,
         %{
           "status" => 200,
           "data" => %{
             "messages" => [
               %{
                 "labelIds" => ["INBOX"],
                 "payload" => %{"headers" => [%{"name" => "Subject", "value" => "Invoice"}]}
               }
             ]
           }
         }}
      end
    })

    assert_raise RuntimeError, ~r/Subject does not match thread subject/, fn ->
      ComposioTools.execute(
        %{
          "tool_slug" => "GMAIL_REPLY_TO_THREAD",
          "arguments" => %{
            "from_email" => "support@example.com",
            "thread_id" => "th_inv",
            "recipient_email" => "lin@example.com",
            "subject" => "Fwd: Invoice",
            "message_body" => "hi"
          }
        },
        @ctx
      )
    end

    assert_received {:strict_reply_req, "GET"}
    refute_received {:strict_reply_req, "POST"}
    assert_received {:composio_call, :delete_proxy_session, [@settings, "sess_fwd_subj"]}
  end
end
