defmodule SalixIM.ConnectPeopleTest do
  @moduledoc """
  The Data policy page finds a person of a connect by name, email or user id
  and shows every id with its name and email (`SalixIM.ConnectPeople`), with the
  provider directories faked: Lark matches a name in the stored copy of its
  Contacts data range, else walks the range, and reads an email or open_id
  directly; Slack asks the workspace directory.
  """

  use SystemsClock.Case, async: false

  alias SalixIM.{ConnectPeople, MemoryWriters}
  alias SalixIM.ProviderObservations
  alias SalixStore.{CasRecord, Ids, Keys, S3}

  defmodule FakeDirectory do
    @moduledoc "Lark's contact API and Slack's users API, as far as the page reads them."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      conn = fetch_query_params(conn)
      {:ok, raw, conn} = read_body(conn)
      params = Map.merge(conn.query_params, decode(raw))
      path = "/" <> Enum.join(conn.path_info, "/")

      answer =
        if get_req_header(conn, "authorization") == ["Bearer broken"],
          do: %{"code" => 40_004, "msg" => "no dept authority error"},
          else: answer(conn.method, path, params)

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(answer))
    end

    defp decode(""), do: %{}

    defp decode(raw) do
      case Jason.decode(raw) do
        {:ok, %{} = body} -> body
        _ -> URI.decode_query(raw)
      end
    end

    defp answer("POST", "/open-apis/auth/v3/tenant_access_token/internal", %{
           "app_id" => "cli_broken"
         }),
         do: %{"code" => 0, "tenant_access_token" => "broken", "expire" => 7200}

    defp answer("POST", "/open-apis/auth/v3/tenant_access_token/internal", _),
      do: %{"code" => 0, "tenant_access_token" => "t", "expire" => 7200}

    # The data range is the whole tenant: Ann sits in a sub-department.
    defp answer("GET", "/open-apis/contact/v3/scopes", _),
      do: %{"code" => 0, "data" => %{"department_ids" => ["0"], "has_more" => false}}

    defp answer("GET", "/open-apis/contact/v3/departments/0/children", _),
      do: %{
        "code" => 0,
        "data" => %{
          "items" => [
            %{
              "open_department_id" => "od_sales",
              "name" => "Sales",
              "parent_department_id" => "0"
            }
          ],
          "has_more" => false
        }
      }

    defp answer("GET", "/open-apis/contact/v3/users/find_by_department", %{
           "department_id" => "od_sales"
         }),
         do: %{"code" => 0, "data" => %{"items" => [lark_ann()], "has_more" => false}}

    defp answer("GET", "/open-apis/contact/v3/users/find_by_department", _),
      do: %{"code" => 0, "data" => %{"items" => [], "has_more" => false}}

    defp answer("GET", "/open-apis/contact/v3/users/ou_ann", _),
      do: %{"code" => 0, "data" => %{"user" => lark_ann()}}

    defp answer("GET", "/open-apis/contact/v3/users/ou_bob", _),
      do: %{"code" => 0, "data" => %{"user" => %{"name" => "Bob", "email" => "bob@acme.test"}}}

    defp answer("POST", "/open-apis/contact/v3/users/batch_get_id", %{
           "emails" => ["bob@acme.test"]
         }),
         do: %{
           "code" => 0,
           "data" => %{"user_list" => [%{"user_id" => "ou_bob", "email" => "bob@acme.test"}]}
         }

    # An address nobody in the data range holds.
    defp answer("POST", "/open-apis/contact/v3/users/batch_get_id", %{"emails" => [email]}),
      do: %{"code" => 0, "data" => %{"user_list" => [%{"email" => email}]}}

    defp answer("POST", "/api/users.lookupByEmail", %{"email" => "cat@acme.test"}),
      do: %{"ok" => true, "user" => slack_user("U02CAT", "Cat Chen", "cat@acme.test")}

    defp answer("POST", "/api/users.info", %{"user" => "U02CAT"}),
      do: %{"ok" => true, "user" => slack_user("U02CAT", "Cat Chen", "cat@acme.test")}

    defp answer("POST", "/api/users.lookupByEmail", %{"email" => "cathy@guest.test"}),
      do: %{"ok" => true, "user" => slack_guest()}

    defp answer("POST", "/api/users.info", %{"user" => "U05GST"}),
      do: %{"ok" => true, "user" => slack_guest()}

    defp answer("POST", "/api/users.list", _),
      do: %{
        "ok" => true,
        "members" => [
          slack_user("U02CAT", "Cat Chen", "cat@acme.test"),
          slack_user("U03DAN", "Dan Wu", "dan@acme.test"),
          Map.put(slack_user("U04OLD", "Cat Old", "old@acme.test"), "deleted", true),
          slack_guest(),
          Map.put(slack_user("U06MLT", "Cat Multi", "multi@acme.test"), "is_restricted", true),
          Map.put(slack_user("U07EXT", "Cat Partner", "cat@partner.test"), "is_stranger", true),
          Map.put(slack_user("U08OTH", "Cat Other", "cat@other.test"), "team_id", "T2"),
          Map.put(
            slack_user("U09INV", "Cat Invited", "invited@acme.test"),
            "is_invited_user",
            true
          )
        ],
        "response_metadata" => %{"next_cursor" => ""}
      }

    defp answer(_method, _path, _params),
      do: %{"code" => 99_999, "ok" => false, "error" => "not_faked"}

    defp lark_ann,
      do: %{
        "open_id" => "ou_ann",
        "name" => "孙宽",
        "email" => "ann@acme.test",
        "department_ids" => ["od_sales"]
      }

    # A single-channel guest of the workspace.
    defp slack_guest,
      do:
        Map.merge(slack_user("U05GST", "Cathy Guest", "cathy@guest.test"), %{
          "is_restricted" => true,
          "is_ultra_restricted" => true
        })

    defp slack_user(id, name, email),
      do: %{
        "id" => id,
        "team_id" => "T1",
        "name" => String.downcase(name),
        "profile" => %{"real_name" => name, "email" => email}
      }
  end

  setup do
    previous = %{
      s3: SystemsRuntime.get_env(:salix_store, :s3_backend),
      lark: SystemsRuntime.get_env(:salix_im, :lark_api_base_url),
      slack: SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
    }

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)
    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)

    bandit =
      start_supervised!(
        {Bandit,
         plug: FakeDirectory,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, "http://127.0.0.1:#{port}/open-apis")
    SystemsRuntime.put_env(:salix_im, :slack_api_base_url, "http://127.0.0.1:#{port}/api")
    SalixIM.Provider.Lark.API.reset_token_cache()

    on_exit(fn ->
      for {key, value} <- [
            {{:salix_store, :s3_backend}, previous.s3},
            {{:salix_im, :lark_api_base_url}, previous.lark},
            {{:salix_im, :slack_api_base_url}, previous.slack}
          ] do
        {app, name} = key

        if is_nil(value),
          do: SystemsRuntime.delete_env(app, name),
          else: SystemsRuntime.put_env(app, name, value)
      end

      SalixIM.Provider.Lark.API.reset_token_cache()
    end)

    tenant = Ids.new_tenant_id()
    group = Ids.new_group_id(tenant)

    {:ok, _} =
      S3.put(
        Keys.ctl_group(group),
        Jason.encode!(%{
          "group_id" => group,
          "tenant_id" => tenant,
          "router_conversation_id" => Ids.new_conversation_id(),
          "memory_writers" => %{
            "restricted" => true,
            "writers" => [
              "provider_user|lark-people|ou_ann",
              "provider_user|lark-people|ou_bob"
            ]
          }
        })
      )

    lark =
      connect(tenant, group, "lark-people", %{
        "provider" => "lark",
        "app_id" => "cli_x",
        "app_secret" => "s"
      })

    connect(tenant, group, "slack-people", %{
      "provider" => "slack",
      "bot_token" => "xoxb-test",
      "workspace_id" => "T1"
    })

    :ok = ProviderObservations.upsert_lark_user(lark, %{"open_id" => "ou_ann"})

    {:ok, tenant: tenant, group: group, lark: lark}
  end

  defp connect(tenant, group, connect_id, attrs) do
    record =
      Map.merge(
        %{
          "tenant_id" => tenant,
          "group_id" => group,
          "connect_id" => connect_id,
          "status" => "connected"
        },
        attrs
      )

    {:ok, _} = CasRecord.create(Keys.ctl_im_connect(group, connect_id), record)
    record
  end

  test "a Lark person is found by name in the directory, by email or by open_id", ctx do
    # A person the bot has seen is no better known than anyone else: an event
    # names its sender by id only.
    assert {:ok, [%{"id" => "ou_ann", "name" => "孙宽", "email" => "ann@acme.test"}]} =
             MemoryWriters.people(ctx.tenant, ctx.group, "lark-people", "孙宽")

    assert {:ok, [%{"id" => "ou_bob", "name" => "Bob", "email" => "bob@acme.test"}]} =
             MemoryWriters.people(ctx.tenant, ctx.group, "lark-people", "bob@acme.test")

    assert {:ok, [%{"id" => "ou_bob", "name" => "Bob"}]} =
             MemoryWriters.people(ctx.tenant, ctx.group, "lark-people", "ou_bob")

    # The whole data range was read and nobody matches.
    assert {:ok, []} = MemoryWriters.people(ctx.tenant, ctx.group, "lark-people", "nobody")
  end

  test "a name search the directory refused is not reported as nobody", ctx do
    connect(ctx.tenant, ctx.group, "lark-broken", %{
      "provider" => "lark",
      "app_id" => "cli_broken",
      "app_secret" => "s"
    })

    assert {:error, :directory_incomplete} =
             MemoryWriters.people(ctx.tenant, ctx.group, "lark-broken", "孙宽")
  end

  test "an email lookup that failed, and a connect or list that could not be read, are no nobody",
       ctx do
    # The broken app's directory refuses `batch_get_id` itself.
    connect(ctx.tenant, ctx.group, "lark-broken", %{
      "provider" => "lark",
      "app_id" => "cli_broken",
      "app_secret" => "s"
    })

    assert {:error, :directory_incomplete} =
             MemoryWriters.people(ctx.tenant, ctx.group, "lark-broken", "bob@acme.test")

    # An address nobody holds, read in full, is nobody.
    assert {:ok, []} =
             MemoryWriters.people(ctx.tenant, ctx.group, "lark-people", "eve@acme.test")

    # A connect record that storage did not return is not a missing connect.
    SalixStore.S3.Fake.set_fault(
      {:fail, 503, :get, Keys.ctl_im_connect(ctx.group, "lark-people")}
    )

    assert {:error, {:connect_unavailable, _reason}} =
             MemoryWriters.people(ctx.tenant, ctx.group, "lark-people", "bob@acme.test")

    # A connect list that storage did not return fails the overview, so the
    # inbound principal sync never reads it as "no connects".
    SalixStore.S3.Fake.set_fault({:fail, 503, :list, Keys.ctl_im_connects_prefix(ctx.group)})
    assert {:error, _reason} = MemoryWriters.overview(ctx.tenant, ctx.group)
    assert {:ok, %{"connects" => [_ | _]}} = MemoryWriters.overview(ctx.tenant, ctx.group)
  end

  test "a name in the stored directory is found without a directory walk", ctx do
    # This app's directory refuses every read; only its stored copy names Ann.
    connect(ctx.tenant, ctx.group, "lark-broken", %{
      "provider" => "lark",
      "app_id" => "cli_broken",
      "app_secret" => "s"
    })

    {:ok, _} =
      CasRecord.create(Keys.ctl_im_lark_directory("lark-broken"), %{
        "connect_id" => "lark-broken",
        "complete" => true,
        "synced_at" => SystemsClock.system_time(:millisecond),
        "people" => [
          %{
            "open_id" => "ou_ann",
            "name" => "孙宽",
            "email" => "ann@acme.test",
            "departments" => ["Sales"]
          }
        ]
      })

    assert {:ok, [%{"id" => "ou_ann", "name" => "孙宽", "email" => "ann@acme.test"}]} =
             MemoryWriters.people(ctx.tenant, ctx.group, "lark-broken", "孙宽")
  end

  test "a Slack name finds only full members; a guest is found by exact email or id", ctx do
    # Guests, Slack Connect people of another organization, people of another
    # workspace and people still invited match "cat" too, by name or email.
    assert {:ok, [%{"id" => "U02CAT"}]} =
             MemoryWriters.people(ctx.tenant, ctx.group, "slack-people", "cat")

    assert {:ok, [%{"id" => "U05GST"}]} =
             MemoryWriters.people(ctx.tenant, ctx.group, "slack-people", "cathy@guest.test")

    assert {:ok, [%{"id" => "U05GST"}]} =
             MemoryWriters.people(ctx.tenant, ctx.group, "slack-people", "U05GST")
  end

  test "a Slack person is found by name, email or member id", ctx do
    assert {:ok, [%{"id" => "U02CAT", "name" => "Cat Chen", "email" => "cat@acme.test"}]} =
             MemoryWriters.people(ctx.tenant, ctx.group, "slack-people", "cat")

    assert {:ok, [%{"id" => "U02CAT"}]} =
             MemoryWriters.people(ctx.tenant, ctx.group, "slack-people", "cat@acme.test")

    assert {:ok, [%{"id" => "U02CAT"}]} =
             MemoryWriters.people(ctx.tenant, ctx.group, "slack-people", "U02CAT")

    assert {:ok, []} = MemoryWriters.people(ctx.tenant, ctx.group, "slack-people", "nobody")
  end

  test "a named person's name and email come from the directory, seen by the bot or not", ctx do
    # Before the sender's name was dropped, an event stored its sender_type as
    # the name; such a record names nobody.
    {:ok, _} =
      CasRecord.update(Keys.ctl_im_lark_user("lark-people", "ou_ann"), fn current ->
        Map.merge(current, %{"name" => "user", "email" => ""})
      end)

    assert {:ok, [listed]} = ProviderObservations.list_lark_users("lark-people", "", 50)
    refute Map.has_key?(listed, "name")

    assert {:ok,
            %{
              "ou_ann" => %{"name" => "孙宽", "email" => "ann@acme.test"},
              "ou_bob" => %{"name" => "Bob", "email" => "bob@acme.test"}
            }} =
             MemoryWriters.describe_people(ctx.tenant, ctx.group, "lark-people", [
               "ou_ann",
               "ou_bob"
             ])
  end

  # Telegram has no directory a bot may read: its people are those the bot
  # has heard from.
  test "a Telegram person the bot has heard from is found by name, @username or id", ctx do
    telegram =
      connect(ctx.tenant, ctx.group, "tg-people", %{
        "provider" => "telegram",
        "bot_token" => "123:abc"
      })

    :ok =
      ProviderObservations.upsert_telegram_user(telegram, %{
        "user_id" => "5550001",
        "username" => "zhangwei",
        "display_name" => "张伟"
      })

    :ok =
      ProviderObservations.upsert_telegram_user(telegram, %{
        "user_id" => "5550009",
        "username" => "acme_bot",
        "display_name" => "Acme Bot",
        "is_bot" => true
      })

    for query <- ["张伟", "@zhangwei", "5550001"] do
      assert {:ok, [%{"id" => "5550001", "name" => "张伟 (@zhangwei)", "email" => nil}]} =
               MemoryWriters.people(ctx.tenant, ctx.group, "tg-people", query)
    end

    assert {:ok, []} = MemoryWriters.people(ctx.tenant, ctx.group, "tg-people", "acme_bot")

    assert {:ok, %{"5550001" => %{"name" => "张伟 (@zhangwei)"}}} =
             MemoryWriters.describe_people(ctx.tenant, ctx.group, "tg-people", ["5550001", "404"])
  end

  # The grant picker of a connect's member scope (`SalixIM.ProviderConnects.Members`)
  # reads the same directory.
  test "an admin marks a connect external and grants one person by name until it expires", ctx do
    alias SalixIM.ProviderConnects

    # A connect saved before the member scope existed is the organization's.
    assert {:ok, %{"member_scope" => "organization", "member_grants" => []}} =
             ProviderConnects.get_im_connect_public(ctx.tenant, ctx.group, "slack-people")

    assert {:ok, %{"member_scope" => "external"}} =
             ProviderConnects.set_member_scope(ctx.tenant, ctx.group, "slack-people", "external")

    assert {:error, :invalid_member_scope} =
             ProviderConnects.set_member_scope(ctx.tenant, ctx.group, "slack-people", "everyone")

    assert {:ok,
            %{
              "people" => [%{"subject" => "U02CAT", "email" => "cat@acme.test"}],
              "complete" => true
            }} =
             ProviderConnects.search_member_people(ctx.tenant, ctx.group, "slack-people", "cat")

    # The provider names the person when they are granted.
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, %{"member_grants" => [grant]}} =
             ProviderConnects.put_member_grant(
               ctx.tenant,
               ctx.group,
               "slack-people",
               "U02CAT",
               7,
               "admin@acme.test"
             )

    assert %{"subject" => "U02CAT", "name" => "Cat Chen", "email" => "cat@acme.test"} = grant
    assert grant["expires_at"] - now >= 7 * 86_400_000
    assert grant["granted_by"] == "admin@acme.test"

    # A second grant for the same person replaces the first.
    assert {:ok, %{"member_grants" => [%{"subject" => "U02CAT", "expires_at" => nil}]}} =
             ProviderConnects.put_member_grant(
               ctx.tenant,
               ctx.group,
               "slack-people",
               "U02CAT",
               nil,
               nil
             )

    # Someone the workspace cannot read is not granted; only 1, 7 or 30 days.
    assert {:error, :person_not_found} =
             ProviderConnects.put_member_grant(
               ctx.tenant,
               ctx.group,
               "slack-people",
               "U09NOPE",
               1,
               nil
             )

    assert {:error, :invalid_member_grant} =
             ProviderConnects.put_member_grant(
               ctx.tenant,
               ctx.group,
               "slack-people",
               "U02CAT",
               2,
               nil
             )

    # An expired grant does not count, and the next write drops it.
    key = Keys.ctl_im_connect(ctx.group, "slack-people")

    {:ok, _} =
      CasRecord.update(key, fn rec ->
        Map.update!(rec, "member_grants", fn grants ->
          grants ++
            [%{"subject" => "U03DAN", "email" => "dan@acme.test", "expires_at" => now - 1}]
        end)
      end)

    assert {:ok, %{"member_grants" => [%{"subject" => "U02CAT"}]}} =
             ProviderConnects.get_im_connect_public(ctx.tenant, ctx.group, "slack-people")

    assert {:ok, record} = CasRecord.get(key)
    assert ProviderConnects.member_grant(record, "U03DAN") == nil

    assert {:ok, %{"member_grants" => []}} =
             ProviderConnects.delete_member_grant(ctx.tenant, ctx.group, "slack-people", "U02CAT")

    assert {:ok, %{"member_grants" => []}} = CasRecord.get(key)
  end

  test "another Group's connect is not readable", ctx do
    other = Ids.new_group_id(ctx.tenant)

    assert {:error, :connect_not_found} =
             ConnectPeople.search(ctx.tenant, other, "lark-people", "ann")
  end
end
