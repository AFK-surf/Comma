defmodule Salix.Bindings.LarkCalendarAccountsTest do
  @moduledoc """
  Which Feishu or Lark sign-ins a meeting preparation reads calendars with.
  The team calendar (the picker, `Salix.Bindings.LarkCalendarEnrollment.catalog/2`,
  and the sync of the calendars a team picked, `Salix.Bindings.LarkCalendarSource`)
  reads only as the app, a shared sign-in or an account connected on the CFT
  dashboard: never with a person's own sign-in from a chat, so the Group never
  sees a person's calendar that person did not share. The members' calendars
  read each person's own primary calendar with that person's own sign-in, and
  that sign-in reads nothing else. Under strict Swarm governance only the
  lead's sign-in is used.
  """
  use SystemsClock.Case, async: false

  alias Salix.Bindings.{LarkCalendarEnrollment, LarkCalendarSource}
  alias Salix.Control.OAuthBindings
  alias SalixAgent.OAuthCredentials
  alias SalixCalendar.Server, as: Calendar
  alias SalixStore.{CasRecord, Ids, Keys, S3}

  @connect "imc_calendar"

  defmodule FakeCalendar do
    @moduledoc "Calendar v4 as each identity sees it: `cal_<who>`, `primary_<who>`."
    import Plug.Conn

    def init(opts), do: opts

    def call(conn, _opts) do
      who =
        case get_req_header(conn, "authorization") do
          ["Bearer token-" <> who] -> who
          _bot -> "app"
        end

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(answer(conn.method, conn.request_path, who)))
    end

    defp ok(data), do: %{"code" => 0, "msg" => "success", "data" => data}

    defp answer("POST", "/open-apis/auth/v3/tenant_access_token/internal", _who),
      do: %{"code" => 0, "tenant_access_token" => "t-bot", "expire" => 7200}

    defp answer("GET", "/open-apis/calendar/v4/calendars", who),
      do:
        ok(%{
          "has_more" => false,
          "calendar_list" => [
            %{
              "calendar_id" => "cal_" <> who,
              "summary" => who,
              "type" => "shared",
              "role" => "owner"
            }
          ]
        })

    defp answer("POST", "/open-apis/calendar/v4/calendars/primary", who),
      do: ok(%{"calendars" => [%{"calendar" => %{"calendar_id" => "primary_" <> who}}]})

    defp answer("GET", "/open-apis/calendar/v4/calendars/" <> _events, _who),
      do: ok(%{"has_more" => false, "items" => [], "sync_token" => "sync-1"})

    defp answer(_method, _path, _who), do: %{"code" => 99_999, "msg" => "not faked"}
  end

  setup do
    previous = %{
      s3: SystemsRuntime.get_env(:salix_store, :s3_backend),
      adapters: SystemsRuntime.get_env(:salix_calendar, :source_adapters),
      lark: SystemsRuntime.get_env(:salix_im, :lark_api_base_url),
      feishu: SystemsRuntime.get_env(:salix_im, :feishu_api_base_url)
    }

    SystemsRuntime.put_env(:salix_store, :s3_backend, S3.Fake)

    SystemsRuntime.put_env(:salix_calendar, :source_adapters, %{
      "lark_calendar" => LarkCalendarSource,
      "feishu_calendar" => LarkCalendarSource
    })

    if SystemsRuntime.Proc.whereis(S3.Fake), do: S3.Fake.reset(), else: start_supervised!(S3.Fake)
    SalixAgent.TestSupport.stop_all_agents()

    bandit =
      start_supervised!(
        {Bandit,
         plug: FakeCalendar,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false,
         thousand_island_options: [num_acceptors: 2]}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    SystemsRuntime.put_env(:salix_im, :lark_api_base_url, "http://127.0.0.1:#{port}/open-apis")
    SystemsRuntime.put_env(:salix_im, :feishu_api_base_url, "http://127.0.0.1:#{port}/open-apis")
    SalixIM.Provider.Lark.API.reset_token_cache()
    SalixIM.Provider.Feishu.API.reset_token_cache()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      for {app, key, value} <- [
            {:salix_store, :s3_backend, previous.s3},
            {:salix_calendar, :source_adapters, previous.adapters},
            {:salix_im, :lark_api_base_url, previous.lark},
            {:salix_im, :feishu_api_base_url, previous.feishu}
          ] do
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end

      SalixIM.Provider.Lark.API.reset_token_cache()
      SalixIM.Provider.Feishu.API.reset_token_cache()
    end)

    tenant_id = SalixAgent.TestSupport.new_tenant_id()
    group_id = Ids.new_group_id(tenant_id)
    SalixAgent.TestSupport.create_control_group!(group_id)

    router =
      SalixAgent.TestSupport.create_control_agent_in_group!(tenant_id, group_id, %{
        role: "router",
        group_id: group_id
      })

    SalixAgent.TestSupport.create_control_group!(group_id, %{
      "router_agent_id" => router["agent_id"]
    })

    %{tenant_id: tenant_id, group_id: group_id}
  end

  for provider <- ~w(feishu lark) do
    @provider provider

    describe provider do
      setup ctx do
        provider = @provider

        assert {:ok, _} =
                 CasRecord.create(Keys.ctl_im_connect(ctx.group_id, @connect), %{
                   "tenant_id" => ctx.tenant_id,
                   "group_id" => ctx.group_id,
                   "connect_id" => @connect,
                   "provider" => provider,
                   "status" => "connected",
                   "app_id" => "cli_calendar",
                   "app_secret" => "secret",
                   "bot_open_id" => "ou_bot"
                 })

        alice = person(provider, "ou_alice")
        carol = person(provider, "ou_carol")

        # Alice's and Carol's own sign-ins in a chat, a shared one, one
        # connected on the CFT dashboard, and a member's own sign-in.
        for {name, attribution} <- [
              {"alice", %{"owner" => alice, "authorized_by" => alice}},
              {"carol", %{"owner" => carol, "authorized_by" => carol}},
              {"shared", %{"authorized_by" => alice}},
              {"dashboard",
               %{"authorized_by" => "bft_user|7b0d8c1e-0000-4000-8000-0000000000aa"}},
              {"member", %{"owner" => carol}}
            ] do
          sign_in!(ctx, provider, name, attribution)
        end

        connect = %{
          "provider" => provider,
          "tenant_id" => ctx.tenant_id,
          "group_id" => ctx.group_id,
          "connect_id" => @connect,
          "status" => "connected",
          "app_id" => "cli_calendar",
          "app_secret" => "secret"
        }

        %{provider: provider, alice: alice, connect: connect}
      end

      test "the team calendar never reads with a person's own sign-in; the members' calendars do, each only for its person",
           ctx do
        p = ctx.provider

        # The picker lists the app's and the Group's own sign-ins' calendars,
        # not Alice's or Carol's.
        assert catalog(ctx) == [
                 {"app", "cal_app"},
                 {"#{p}-dashboard", "cal_dashboard"},
                 {"#{p}-shared", "cal_shared"}
               ]

        # A team calendar picked as Alice (a setting saved before) is not read
        # with her sign-in; one picked as a shared account is.
        assert {:ok, team} = resolve_team(ctx, ["#{p}-alice", "#{p}-shared"])
        assert {:error, :lark_calendar_account_unavailable} = access(ctx, team, "#{p}-alice")
        shared = "#{p}-shared"
        assert {:ok, %{account: ^shared}} = access(ctx, team, shared)

        assert {:error, :lark_calendar_account_unavailable} =
                 LarkCalendarSource.identity(p, ctx.connect, "#{p}-alice")

        # The members' calendars read Alice's own primary calendar with her own
        # sign-in, never a member's own sign-in.
        assert {:ok, 4} = LarkCalendarEnrollment.member_account_count(p, ctx.group_id)
        assert {:ok, members} = resolve_members(ctx)
        alice_unit = Enum.find(members["units"], &(&1["account_id"] == "#{p}-alice"))
        carol_unit = Enum.find(members["units"], &(&1["account_id"] == "#{p}-carol"))
        assert [%{"calendar_id" => "primary_alice"} = own] = alice_unit["calendars"]
        refute Enum.any?(members["units"], &(&1["account_id"] == "#{p}-member"))

        assert {:ok, source} =
                 Calendar.get_source(ctx.group_id, alice_unit["calendar_id"], own["source_id"])

        alice = "#{p}-alice"

        assert {:ok, %{account: ^alice, calendar_id: "primary_alice"}} =
                 LarkCalendarSource.access(source)

        # Alice's sign-in reads only in her own meeting calendar, not in Carol's.
        assert {:error, :lark_calendar_account_unavailable} =
                 LarkCalendarSource.access(
                   Map.merge(source, %{"calendar_id" => carol_unit["calendar_id"]})
                 )
      end

      test "under strict governance the team calendar reads only as the lead", ctx do
        p = ctx.provider

        SalixAgent.TestSupport.create_control_group!(ctx.group_id, %{
          "strict_governance" => true,
          "lead_principals" => [ctx.alice],
          "lead_user_ids" => []
        })

        assert catalog(ctx) == [
                 {"app", "cal_app"},
                 {"#{p}-alice", "cal_alice"},
                 {"#{p}-shared", "cal_shared"}
               ]

        assert {:ok, team} = resolve_team(ctx, ["#{p}-alice", "#{p}-carol"])
        alice = "#{p}-alice"
        assert {:ok, %{account: ^alice}} = access(ctx, team, alice)
        assert {:error, :lark_calendar_account_unavailable} = access(ctx, team, "#{p}-carol")
      end
    end
  end

  defp person(provider, open_id) do
    origin = %{
      "provider" => provider,
      "source_actor_type" => "provider_user",
      "principal_ref" => %{"connect_id" => @connect, "subject_id" => open_id},
      "provider_context" => %{"connect_id" => @connect, "chat_id" => "oc_team"}
    }

    OAuthCredentials.origin_person(origin)
  end

  defp sign_in!(ctx, provider, name, attribution) do
    connection_id = "conn-#{name}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(
        connection_id,
        Map.merge(
          %{
            "connection_id" => connection_id,
            "provider" => provider,
            "access_token" => "token-#{name}",
            "expires_at" => SystemsClock.system_time(:millisecond) + 86_400_000,
            "provider_account_id" => "ou_oauth_#{name}",
            "provider_account_name" => name
          },
          attribution
        )
      )

    {:ok, _binding, _previous} =
      OAuthBindings.put(
        ctx.tenant_id,
        ctx.group_id,
        provider,
        "#{provider}-#{name}",
        connection_id
      )
  end

  defp catalog(ctx) do
    assert {:ok, calendars} = LarkCalendarEnrollment.catalog(ctx.provider, ctx.connect)
    calendars |> Enum.map(&{&1["account_id"], &1["calendar_id"]}) |> Enum.sort()
  end

  defp identity(ctx),
    do: %{"provider" => ctx.provider, "tenant_id" => ctx.tenant_id, "group_id" => ctx.group_id}

  defp resolve_team(ctx, aliases) do
    LarkCalendarEnrollment.resolve(
      %{
        "connect_id" => @connect,
        "chat_id" => "oc_team",
        "calendar_selections" =>
          Enum.map(aliases, &%{"account_id" => &1, "calendar_id" => "cal_" <> &1})
      },
      identity(ctx)
    )
  end

  defp resolve_members(ctx),
    do:
      LarkCalendarEnrollment.resolve(
        %{
          "connect_id" => @connect,
          "calendar_scope" => "members",
          "personal_preparation" => true
        },
        identity(ctx)
      )

  defp access(ctx, team, alias_name) do
    %{"source_id" => source_id} = Enum.find(team["calendars"], &(&1["account_id"] == alias_name))
    assert {:ok, source} = Calendar.get_source(ctx.group_id, team["calendar_id"], source_id)
    LarkCalendarSource.access(source)
  end
end
