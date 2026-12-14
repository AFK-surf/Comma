defmodule BridgeForTeamsWeb.OperatorDigestBriefingTest do
  @moduledoc """
  End-to-end R3 verification for the AI colleague daily lead briefing contract:
  - Real `Operators.hire/3` bootstrap -> `SalixCluster.Schedules.fire/3` ->
    real `SalixAgent` delivery & tool call (no hand-crafted `trusted_origins`),
    proving the sealed `operator_digest_schedule` origin is non-human and
    reaches `swarm.slack_lead_briefing`.
  - Mixed activation (digest schedule + external message) is rejected.
  - Persistent `CasRecord` toggle (`set_enabled`) defaults to off, rejects
    non-leads / group chats / schedules, and accepts only the direct lead's DM.
  - Atomic daily claim prevents replay/duplicate sends, allows retry on
    explicit retryable failure, enters `pending_verification` on ambiguous
    timeout or receipt-write failure, and isolates manual lead requests.
  - Unified outbound fence (`SalixIM.OperatorAudience.authorize_outbound/6`)
    blocks generic Slack writes Mon-Thu, admits only lead-verified
    `slack.send_dm` on Fridays, and leaves ordinary human turns untouched.
  - Monday daily briefing never touches `/REPORTS.md` (`overview` report stays
    `pending`), while Friday's three-line report flips it to `ready`.
  """
  use BridgeForTeamsWeb.DashboardCase, async: false

  alias BridgeForTeams.{Memberships, Operators, Repo}
  alias BridgeForTeams.Operators.DigestBriefing
  alias BridgeForTeams.Salix.Erpc
  alias BridgeForTeams.Schema.Agent, as: BftAgent
  alias BridgeForTeams.Schema.Project
  alias BridgeForTeams.TestSupport.CanonicalAgentClient
  alias SalixAgent.Principal
  alias SalixAgent.Tools.OperatorLeadBriefing, as: Tool
  alias SalixCluster.Schedules
  alias SalixIM.OperatorAudience

  @connect "imc_slack_briefing"
  @workspace_id "T_BRIEFING"
  @lead_slack_id "U_LEAD_01"
  @other_slack_id "U_OTHER_02"

  defmodule DirectoryClient do
    use BridgeForTeams.TestSupport.CanonicalAgentClient
    @moduledoc false

    def set_directory(map), do: :persistent_term.put({__MODULE__, :directory}, map)
    def clear_directory, do: :persistent_term.erase({__MODULE__, :directory})

    def data_policy_people(_tenant_id, _group_id, connect_id, email) do
      dir = :persistent_term.get({__MODULE__, :directory}, %{})

      case Map.get(dir, {connect_id, email}) do
        nil -> {:ok, []}
        id -> {:ok, [%{"id" => id, "email" => email}]}
      end
    end
  end

  defmodule RecordingLLM do
    @behaviour SalixAgent.LLM
    @moduledoc false

    def set_owner(pid) do
      :persistent_term.put({__MODULE__, :owner}, pid)
    end

    def clear_owner do
      :persistent_term.erase({__MODULE__, :owner})
    end

    @impl true
    def complete(messages, tools) do
      notify(messages)
      SalixAgent.LLM.Mock.complete(messages, tools)
    end

    @impl true
    def complete_stream(messages, tools, on_delta) do
      notify(messages)
      SalixAgent.LLM.Mock.complete_stream(messages, tools, on_delta)
    end

    @impl true
    def complete_stream(messages, tools, on_delta, opts) do
      notify(messages)
      SalixAgent.LLM.Mock.complete_stream(messages, tools, on_delta, opts)
    end

    defp notify(messages) do
      case :persistent_term.get({__MODULE__, :owner}, nil) do
        pid when is_pid(pid) -> send(pid, {:recording_llm_messages, messages})
        _ -> :ok
      end
    end
  end

  setup %{conn: conn} do
    SalixStore.Repo.query!("WITH _a AS (DELETE FROM schedule_runs) DELETE FROM schedules")
    SalixAgent.TestSupport.stop_all_agents()
    SalixStore.S3.Fake.reset()

    %{user: owner, org: org} = register_and_log_in_user(%{conn: conn})
    lead = user_fixture()
    {:ok, _} = Memberships.put_org_member(org.id, lead.id, "member")

    {:ok, project} =
      Operators.hire(org, owner, %{
        "name" => "Triage colleague",
        "role_template" => "customer_support",
        "charter" => "Watch support channels and escalate real gaps to lead.",
        "lead_user_id" => lead.id
      })

    CanonicalAgentClient.drain()
    project = Repo.get!(Project, project.id)

    previous_salix_client = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    previous_group_ctx = SystemsRuntime.get_env(:salix_agent, :group_context_mod)
    previous_digest_mod = SystemsRuntime.get_env(:salix_agent, :operator_digest_mod)
    previous_llm = SystemsRuntime.get_env(:salix_agent, :llm)

    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, DirectoryClient)
    SystemsRuntime.put_env(:salix_agent, :group_context_mod, Salix.Bindings.AgentGroupContext)
    SystemsRuntime.put_env(:salix_agent, :operator_digest_mod, Salix.Bindings.Operators)

    on_exit(fn ->
      RecordingLLM.clear_owner()
      DirectoryClient.clear_directory()
      SalixAgent.TestSupport.stop_all_agents()
      SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous_salix_client)

      if previous_group_ctx,
        do: SystemsRuntime.put_env(:salix_agent, :group_context_mod, previous_group_ctx),
        else: SystemsRuntime.delete_env(:salix_agent, :group_context_mod)

      if previous_digest_mod,
        do: SystemsRuntime.put_env(:salix_agent, :operator_digest_mod, previous_digest_mod),
        else: SystemsRuntime.delete_env(:salix_agent, :operator_digest_mod)

      if previous_llm,
        do: SystemsRuntime.put_env(:salix_agent, :llm, previous_llm),
        else: SystemsRuntime.delete_env(:salix_agent, :llm)
    end)

    DirectoryClient.set_directory(%{{@connect, lead.email} => @lead_slack_id})

    router =
      Repo.get_by!(BftAgent, project_id: project.id, role: "router", slot: "router")

    %{
      org: org,
      owner: owner,
      lead: lead,
      project: project,
      router_id: router.salix_agent_id
    }
  end

  defp fake_connect(org, project) do
    %{
      "id" => @connect,
      "tenant_id" => org.salix_tenant_id,
      "group_id" => project.salix_group_id,
      "provider" => "slack",
      "workspace_id" => @workspace_id,
      "team_id" => @workspace_id,
      "bot_user_id" => "U_BOT_SELF"
    }
  end

  defp stub_verifier(opts) do
    items_by_key = Keyword.get(opts, :items_by_key, %{})

    fn _connect, items ->
      {verified, rejected_rec?} =
        Enum.reduce(items, {[], false}, fn item, {acc, rej?} ->
          key = item["dedupe_key"]

          case Map.get(items_by_key, key) do
            nil ->
              {acc, rej?}

            meta ->
              occ = meta["independent_occurrences"] || 1

              if item["kind"] == "recurrence" and occ < 3 do
                {acc, true}
              else
                entry = %{
                  "kind" => item["kind"],
                  "dedupe_key" => key,
                  "verified_last_ts" => meta["last_ts"],
                  "permalink" => meta["permalink"] || "https://team.slack.com/archives/C1/p1",
                  "summary" => item["summary"],
                  "needs_verification" => item["needs_verification"] != false,
                  "independent_occurrences" => occ
                }

                {[entry | acc], rej?}
              end
          end
        end)

      {:ok, Enum.reverse(verified), rejected_rec?}
    end
  end

  defp lead_dm_ctx(org, project, router_id, user_id \\ @lead_slack_id, channel_type \\ "im") do
    source_id = "slack:#{@connect}:1700000000.000100"

    origin = %{
      "provider" => "slack",
      "connect_id" => @connect,
      "source_message_id" => source_id,
      "source_actor_type" => "provider_user",
      "source_actor_id" => user_id,
      "principal_ref" => %{"connect_id" => @connect, "subject_id" => user_id},
      "provider_context" => %{
        "connect_id" => @connect,
        "channel_type" => channel_type,
        "message_id" => "1700000000.000100"
      }
    }

    %{
      agent_id: router_id,
      role: "router",
      tenant_id: org.salix_tenant_id,
      group_id: project.salix_group_id,
      source_message_ids: [source_id],
      activation_source_message_ids: [source_id],
      trusted_origin: origin,
      trusted_origins: [origin]
    }
  end

  describe "real schedule fire -> sealed operator_digest_schedule origin" do
    test "Operators digest schedule has no ifc_creator and fires a non-human sealed origin into SalixAgent",
         %{project: project, router_id: router_id} do
      schedule_id = Operators.schedule_id(project, "digest")
      {:ok, schedule} = Schedules.get(schedule_id)
      assert schedule["agent_id"] == router_id
      refute Map.get(schedule, "ifc_creator")

      # Monday 2027-01-04 18:00:00Z
      mon_ms = DateTime.to_unix(~U[2027-01-04 18:00:00Z], :millisecond)

      # Verify real sealing produces a non-human origin
      assert {:ok, sealed} =
               Salix.Bindings.Operators.seal_digest_schedule(schedule_id, schedule, mon_ms)

      assert sealed["provider"] == "operator_digest_schedule"
      assert sealed["schedule_id"] == schedule_id
      assert sealed["project_id"] == project.id
      assert sealed["group_id"] == project.salix_group_id
      assert sealed["agent_id"] == router_id
      assert sealed["scheduled_for_ms"] == mon_ms
      refute Principal.human_authored?(sealed)

      # Real end-to-end schedule fire -> SalixAgent.deliver -> scripted LLM invokes
      # `swarm.slack_lead_briefing` with action: "set_enabled" (schedule cannot enable)
      # and action: "send" (default toggle off -> briefing_disabled).
      SalixAgent.TestSupport.configure_platform_models!()
      RecordingLLM.set_owner(self())
      SystemsRuntime.put_env(:salix_agent, :llm, RecordingLLM)

      SalixAgent.LLM.Mock.script([
        {:assistant, "",
         [
           %{
             id: "tc_briefing_enable",
             name: "call",
             args: %{
               "tool" => "swarm.slack_lead_briefing",
               "params" => %{
                 "action" => "set_enabled",
                 "connect_id" => @connect,
                 "enabled" => true
               }
             }
           },
           %{
             id: "tc_briefing_send",
             name: "call",
             args: %{
               "tool" => "swarm.slack_lead_briefing",
               "params" => %{
                 "action" => "send",
                 "connect_id" => @connect,
                 "items" => [
                   %{
                     "kind" => "commitment",
                     "dedupe_key" => "slack:C1:1700000000.000100",
                     "summary" => "Follow up on customer outage"
                   }
                 ]
               }
             }
           }
         ]},
        {:final, "Waiting for tool results."},
        {:final, "Done."}
      ])

      assert {:ok, _} = Schedules.fire(schedule, mon_ms, now: mon_ms)

      all_text =
        collect_llm_text_until(
          fn text -> text =~ "direct lead" and text =~ "briefing_disabled" end,
          6
        )

      assert all_text =~ "direct lead"
      assert all_text =~ "briefing_disabled"
      refute DigestBriefing.enabled?(project.salix_group_id, @connect)
    end

    test "mixed activation (digest schedule + external message) is rejected",
         %{org: org, project: project, router_id: router_id} do
      schedule_id = Operators.schedule_id(project, "digest")
      {:ok, schedule} = Schedules.get(schedule_id)
      mon_ms = DateTime.to_unix(~U[2027-01-04 18:00:00Z], :millisecond)
      {:ok, sealed} = Salix.Bindings.Operators.seal_digest_schedule(schedule_id, schedule, mon_ms)

      mixed_ctx = %{
        agent_id: router_id,
        role: "router",
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        source_message_ids: ["schedule:#{schedule_id}:#{mon_ms}"],
        activation_source_message_ids: [
          "schedule:#{schedule_id}:#{mon_ms}",
          "slack:#{@connect}:1700000001.000100"
        ],
        trusted_origins: [sealed]
      }

      assert_raise RuntimeError, ~r/mixed_activation|direct lead/, fn ->
        Tool.call(
          %{
            "action" => "send",
            "connect_id" => @connect,
            "items" => [
              %{
                "kind" => "commitment",
                "dedupe_key" => "slack:C1:1700000000.000100",
                "summary" => "Unverified ask"
              }
            ]
          },
          mixed_ctx
        )
      end
    end
  end

  describe "toggle authorization (set_enabled)" do
    test "defaults off; rejects non-lead and group chat; direct lead DM enables persistently",
         %{org: org, project: project, router_id: router_id} do
      refute DigestBriefing.enabled?(project.salix_group_id, @connect)

      # Non-lead private chat rejected
      assert_raise RuntimeError, ~r/not_lead|direct lead/, fn ->
        Tool.call(
          %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true},
          lead_dm_ctx(org, project, router_id, @other_slack_id, "im")
        )
      end

      refute DigestBriefing.enabled?(project.salix_group_id, @connect)

      # Group chat (even from lead) rejected
      assert_raise RuntimeError, ~r/not_private|private chat/, fn ->
        Tool.call(
          %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true},
          lead_dm_ctx(org, project, router_id, @lead_slack_id, "channel")
        )
      end

      refute DigestBriefing.enabled?(project.salix_group_id, @connect)

      # Direct lead private chat enables persistently
      result_json =
        Tool.call(
          %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true},
          lead_dm_ctx(org, project, router_id, @lead_slack_id, "im")
        )

      assert %{"enabled" => true, "connect_id" => @connect} = Jason.decode!(result_json)
      assert DigestBriefing.enabled?(project.salix_group_id, @connect)
    end
  end

  describe "atomic daily claim, dedupe, failure states, manual isolation, and /REPORTS.md" do
    test "covers daily claim, dedupe, retryable retry, ambiguous pending_verification, manual isolation, and /REPORTS.md",
         %{org: org, owner: owner, project: project, router_id: router_id} do
      schedule_id = Operators.schedule_id(project, "digest")
      {:ok, schedule} = Schedules.get(schedule_id)
      connect = fake_connect(org, project)

      # Enable via direct lead DM
      result_json =
        Tool.call(
          %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true},
          lead_dm_ctx(org, project, router_id)
        )

      assert %{"enabled" => true} = Jason.decode!(result_json)

      sent_agent = start_supervised!({Elixir.Agent, fn -> [] end})

      ok_sender = fn _tenant_id, _connect, user_id, text ->
        Elixir.Agent.update(sent_agent, &[%{user_id: user_id, text: text} | &1])
        {:ok, %{"ts" => "1700009999.000100"}}
      end

      verifier =
        stub_verifier(
          items_by_key: %{
            "slack:C1:1700000000.000100" => %{
              "last_ts" => "1700000100.000100",
              "permalink" => "https://team.slack.com/archives/C1/p1700000000000100"
            },
            "slack:C1:1700000200.000100" => %{
              "last_ts" => "1700000300.000100",
              "permalink" => "https://team.slack.com/archives/C1/p1700000200000100"
            },
            "slack:C1:1700000400.000100" => %{
              "last_ts" => "1700000500.000100",
              "permalink" => "https://team.slack.com/archives/C1/p1700000400000100"
            },
            "slack:C1:1700000600.000100" => %{
              "last_ts" => "1700000700.000100",
              "permalink" => "https://team.slack.com/archives/C1/p1700000600000100"
            },
            "slack:C1:1700000800.000100" => %{
              "last_ts" => "1700000900.000100",
              "permalink" => "https://team.slack.com/archives/C1/p1700000800000100",
              "independent_occurrences" => 2
            },
            "slack:C1:1700001000.000100" => %{
              "last_ts" => "1700001100.000100",
              "permalink" => "https://team.slack.com/archives/C1/p1700001000000100",
              "independent_occurrences" => 3
            },
            "slack:C1:1700001200.000100" => %{
              "last_ts" => "1700001300.000100",
              "permalink" => "https://team.slack.com/archives/C1/p1700001200000100"
            }
          }
        )

      base_opts = [
        connect_loader: fn _g, _c -> {:ok, connect} end,
        verifier: verifier,
        sender: ok_sender
      ]

      # 1. Monday: first automatic send succeeds
      mon_ms = DateTime.to_unix(~U[2027-01-04 18:00:00Z], :millisecond)
      {:ok, mon_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, mon_ms)

      mon_req = %{
        "mode" => "digest_schedule",
        "tenant_id" => org.salix_tenant_id,
        "group_id" => project.salix_group_id,
        "agent_id" => router_id,
        "connect_id" => @connect,
        "digest_origin" => mon_origin,
        "items" => [
          %{
            "kind" => "commitment",
            "dedupe_key" => "slack:C1:1700000000.000100",
            "summary" => "Alice promised to patch billing"
          },
          %{
            "kind" => "recurrence",
            "dedupe_key" => "slack:C1:1700000800.000100",
            "summary" => "Only 2 occurrences should be filtered out"
          },
          %{
            "kind" => "recurrence",
            "dedupe_key" => "slack:C1:1700001000.000100",
            "summary" => "3 occurrences should pass"
          }
        ]
      }

      assert {:ok,
              %{"status" => "delivered", "delivered_count" => 2, "local_date" => "2027-01-04"}} =
               DigestBriefing.send_briefing(mon_req, base_opts)

      [sent_mon] = Elixir.Agent.get(sent_agent, & &1)
      assert sent_mon.user_id == @lead_slack_id
      assert sent_mon.text =~ "Alice promised to patch billing"
      assert sent_mon.text =~ "3 occurrences should pass"
      refute sent_mon.text =~ "Only 2 occurrences"
      assert sent_mon.text =~ "[needs verification]"

      # 2. Replay of identical items is skipped as duplicate; a fresh item on the same Monday
      #    date is blocked by the atomic daily claim.
      assert {:ok, %{"status" => "skipped_duplicate", "delivered_count" => 0}} =
               DigestBriefing.send_briefing(mon_req, base_opts)

      mon_second_req =
        Map.put(mon_req, "items", [
          %{
            "kind" => "commitment",
            "dedupe_key" => "slack:C1:1700000200.000100",
            "summary" => "Second Monday send must be blocked by daily claim"
          }
        ])

      assert {:error, :already_delivered_today} =
               DigestBriefing.send_briefing(mon_second_req, base_opts)

      assert length(Elixir.Agent.get(sent_agent, & &1)) == 1

      # 3. /REPORTS.md isolation: Monday briefing MUST keep overview report `pending`
      {:ok, overview_mon} = with_erpc(fn -> Operators.overview(org, project, owner) end)
      assert overview_mon["report"]["status"] == "pending"

      # 4. Tuesday: duplicate item with unchanged verified last_ts -> skipped_duplicate (0 DMs)
      tue_ms = DateTime.to_unix(~U[2027-01-05 18:00:00Z], :millisecond)
      {:ok, tue_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, tue_ms)

      tue_dup_req =
        mon_req
        |> Map.put("digest_origin", tue_origin)
        |> Map.put("items", [
          %{
            "kind" => "commitment",
            "dedupe_key" => "slack:C1:1700000000.000100",
            "summary" => "Same item unchanged"
          }
        ])

      assert {:ok, %{"status" => "skipped_duplicate", "delivered_count" => 0}} =
               DigestBriefing.send_briefing(tue_dup_req, base_opts)

      assert length(Elixir.Agent.get(sent_agent, & &1)) == 1

      # 5. Tuesday with a fresh item: explicit retryable failure allows retry -> succeeds
      tue_fresh_req =
        tue_dup_req
        |> Map.put("items", [
          %{
            "kind" => "commitment",
            "dedupe_key" => "slack:C1:1700000200.000100",
            "summary" => "Bob to check webhook retries"
          }
        ])

      retryable_opts =
        Keyword.put(base_opts, :sender, fn _t, _c, _u, _txt ->
          {:error, {:retryable, "rate_limited"}}
        end)

      assert {:error, {:retryable, "rate_limited"}} =
               DigestBriefing.send_briefing(tue_fresh_req, retryable_opts)

      assert {:ok,
              %{"status" => "delivered", "delivered_count" => 1, "local_date" => "2027-01-05"}} =
               DigestBriefing.send_briefing(tue_fresh_req, base_opts)

      # 6. Wednesday: ambiguous timeout error -> pending_verification -> blocks blind resend
      wed_ms = DateTime.to_unix(~U[2027-01-06 18:00:00Z], :millisecond)
      {:ok, wed_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, wed_ms)

      wed_req =
        tue_fresh_req
        |> Map.put("digest_origin", wed_origin)
        |> Map.put("items", [
          %{
            "kind" => "commitment",
            "dedupe_key" => "slack:C1:1700000400.000100",
            "summary" => "Ambiguous timeout item"
          }
        ])

      timeout_opts =
        Keyword.put(base_opts, :sender, fn _t, _c, _u, _txt ->
          {:error, {:ambiguous, "request timed out"}}
        end)

      assert {:error, :pending_verification} =
               DigestBriefing.send_briefing(wed_req, timeout_opts)

      assert {:error, :pending_verification} =
               DigestBriefing.send_briefing(wed_req, base_opts)

      # 7. Thursday: send succeeds but receipt write fails -> pending_verification -> blocks resend
      thu_ms = DateTime.to_unix(~U[2027-01-07 18:00:00Z], :millisecond)
      {:ok, thu_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, thu_ms)

      thu_req =
        wed_req
        |> Map.put("digest_origin", thu_origin)
        |> Map.put("items", [
          %{
            "kind" => "commitment",
            "dedupe_key" => "slack:C1:1700000600.000100",
            "summary" => "Receipt failure item"
          }
        ])

      receipt_fail_opts =
        Keyword.put(base_opts, :receipt_writer, fn _g, _c, _w, _items -> {:error, :s3_down} end)

      assert {:error, :pending_verification} =
               DigestBriefing.send_briefing(thu_req, receipt_fail_opts)

      assert {:error, :pending_verification} =
               DigestBriefing.send_briefing(thu_req, base_opts)

      # 8. Friday automatic schedule is rejected by send_briefing (Friday uses weekly 3-line report)
      fri_ms = DateTime.to_unix(~U[2027-01-08 18:00:00Z], :millisecond)
      {:ok, fri_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, fri_ms)
      fri_req = Map.put(thu_req, "digest_origin", fri_origin)
      assert {:error, :outside_mon_thu_window} = DigestBriefing.send_briefing(fri_req, base_opts)

      # 9. Manual lead private request works even after disabling toggle and does not consume daily claim
      off_json =
        Tool.call(
          %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => false},
          lead_dm_ctx(org, project, router_id)
        )

      assert %{"enabled" => false} = Jason.decode!(off_json)

      manual_req = %{
        "mode" => "manual_lead",
        "tenant_id" => org.salix_tenant_id,
        "group_id" => project.salix_group_id,
        "agent_id" => router_id,
        "connect_id" => @connect,
        "requester_principal" => "provider_user|#{@connect}|#{@lead_slack_id}",
        "items" => [
          %{
            "kind" => "commitment",
            "dedupe_key" => "slack:C1:1700001200.000100",
            "summary" => "On-demand lead preview"
          }
        ]
      }

      assert {:ok, %{"status" => "delivered", "mode" => "manual_lead", "delivered_count" => 1}} =
               DigestBriefing.send_briefing(manual_req, base_opts)

      # 10. Writing Friday's three-line weekly report to /REPORTS.md flips overview to `ready`
      friday_report = """
      # Reports

      ## 2027-01-08
      - Handled 14 support threads this week.
      - Escalated 2 billing regressions to engineering.
      - Need confirmation on refund escalation SLA next week.
      """

      assert {:ok, _} = Erpc.write_agent_file(router_id, "/REPORTS.md", friday_report)

      {:ok, overview_fri} = with_erpc(fn -> Operators.overview(org, project, owner) end)
      assert overview_fri["report"]["status"] == "ready"
      refute inspect(overview_fri["report"]) =~ "slack:C1:"
    end
  end

  describe "unified outbound fence (OperatorAudience.authorize_outbound/6)" do
    defmodule InternalLeadSlackPlug do
      @moduledoc false
      import Plug.Conn

      def init(opts), do: opts

      def call(conn, _opts) do
        body =
          if String.ends_with?(conn.request_path, "/users.info") do
            %{
              "ok" => true,
              "user" => %{
                "id" => "U_LEAD_01",
                "team_id" => "T_BRIEFING",
                "is_restricted" => false,
                "is_ultra_restricted" => false,
                "is_stranger" => false,
                "deleted" => false
              }
            }
          else
            %{"ok" => true}
          end

        conn
        |> put_resp_content_type("application/json")
        |> send_resp(200, Jason.encode!(body))
      end
    end

    test "Mon-Thu blocks generic Slack writes/DMs; Friday allows only lead DM; human turns unaffected",
         %{org: org, project: project, router_id: router_id} do
      prev_base = SystemsRuntime.get_env(:salix_im, :slack_api_base_url)
      slack_base = SalixIM.TestSupport.BanditServer.serve_shared_plug!(InternalLeadSlackPlug)
      SystemsRuntime.put_env(:salix_im, :slack_api_base_url, slack_base)

      on_exit(fn ->
        if prev_base,
          do: SystemsRuntime.put_env(:salix_im, :slack_api_base_url, prev_base),
          else: SystemsRuntime.delete_env(:salix_im, :slack_api_base_url)
      end)

      schedule_id = Operators.schedule_id(project, "digest")
      {:ok, schedule} = Schedules.get(schedule_id)

      connect =
        fake_connect(org, project)
        |> Map.put("oauth_completed_at", 1_700_000_000_000)
        |> Map.put("bot_token", "xoxb-test-token")

      mon_ms = DateTime.to_unix(~U[2027-01-04 18:00:00Z], :millisecond)
      {:ok, mon_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, mon_ms)

      mon_ctx = %{
        activation_source_message_ids: ["schedule:#{schedule_id}:#{mon_ms}"],
        source_message_ids: ["schedule:#{schedule_id}:#{mon_ms}"],
        trusted_origins: [mon_origin]
      }

      scope = %{
        tenant_id: org.salix_tenant_id,
        group_id: project.salix_group_id,
        agent_id: router_id
      }

      # Mon-Thu: blocks post_message, post_task_card, and even lead send_dm
      assert {:error, :digest_outbound_forbidden} =
               OperatorAudience.authorize_outbound(
                 scope,
                 connect,
                 "slack",
                 "slack.post_message",
                 %{"channel" => "C1", "text" => "nudge"},
                 tool_context: mon_ctx
               )

      assert {:error, :digest_outbound_forbidden} =
               OperatorAudience.authorize_outbound(
                 scope,
                 connect,
                 "slack",
                 "slack.post_task_card",
                 %{"channel" => "C1", "task_id" => "t1"},
                 tool_context: mon_ctx
               )

      assert {:error, :digest_outbound_forbidden} =
               OperatorAudience.authorize_outbound(
                 scope,
                 connect,
                 "slack",
                 "slack.send_dm",
                 %{"user_id" => @lead_slack_id, "text" => "manual dm"},
                 tool_context: mon_ctx
               )

      # Friday: allows server-verified direct lead send_dm, blocks non-lead send_dm and channel posts
      fri_ms = DateTime.to_unix(~U[2027-01-08 18:00:00Z], :millisecond)
      {:ok, fri_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, fri_ms)

      fri_ctx = %{
        activation_source_message_ids: ["schedule:#{schedule_id}:#{fri_ms}"],
        source_message_ids: ["schedule:#{schedule_id}:#{fri_ms}"],
        trusted_origins: [fri_origin]
      }

      assert :ok =
               OperatorAudience.authorize_outbound(
                 scope,
                 connect,
                 "slack",
                 "slack.send_dm",
                 %{"user_id" => @lead_slack_id, "text" => "Friday 3-line report"},
                 tool_context: fri_ctx
               )

      assert {:error, :digest_outbound_forbidden} =
               OperatorAudience.authorize_outbound(
                 scope,
                 connect,
                 "slack",
                 "slack.send_dm",
                 %{"user_id" => @other_slack_id, "text" => "wrong recipient"},
                 tool_context: fri_ctx
               )

      assert {:error, :digest_outbound_forbidden} =
               OperatorAudience.authorize_outbound(
                 scope,
                 connect,
                 "slack",
                 "slack.post_message",
                 %{"channel" => "C1", "text" => "public channel"},
                 tool_context: fri_ctx
               )

      # Ordinary human turn: digest fence does not block
      human_ctx = %{
        activation_source_message_ids: ["slack:#{@connect}:1700000000.000100"],
        source_message_ids: ["slack:#{@connect}:1700000000.000100"],
        trusted_origins: [
          %{
            "provider" => "slack",
            "connect_id" => @connect,
            "provider_context" => %{"channel_type" => "im"},
            "source_actor_type" => "provider_user",
            "source_actor_id" => @lead_slack_id
          }
        ]
      }

      assert :ok =
               OperatorAudience.authorize_outbound(
                 scope,
                 connect,
                 "slack",
                 "slack.send_dm",
                 %{"user_id" => @lead_slack_id, "text" => "normal reply"},
                 tool_context: human_ctx
               )
    end
  end

  describe "R4 unstubbed E2E via Req Plug" do
    defmodule MirrorEnabledStub do
      @moduledoc false
      def enabled?, do: true
    end

    defmodule E2EMirrorReader do
      @moduledoc false
      use Elixir.Agent

      def start_link(_ \\ []),
        do: Elixir.Agent.start_link(fn -> %{messages: %{}} end, name: __MODULE__)

      def put_messages(channel_id, msgs) do
        Elixir.Agent.update(__MODULE__, &put_in(&1, [:messages, channel_id], msgs))
      end

      def search(_workspace_scope, opts) do
        ch = Keyword.fetch!(opts, :channel_id)
        after_us = Keyword.get(opts, :after_us, 0)
        before_us = Keyword.get(opts, :before_us, 9_999_999_999_999_999)
        limit = Keyword.get(opts, :limit, 200)

        rows =
          Elixir.Agent.get(__MODULE__, &Map.get(&1.messages, ch, []))
          |> Enum.filter(fn m ->
            m["deleted"] != true and m["_ts_us"] >= after_us and m["_ts_us"] < before_us
          end)
          |> Enum.sort_by(& &1["_ts_us"], :desc)
          |> Enum.take(limit)
          |> Enum.map(&Map.drop(&1, ["_ts_us", "_event_date"]))

        {:ok, %{messages: rows, next_cursor: nil, has_more?: false}}
      end

      def latest_states(scope, ts_us_list) do
        ch = scope["channel_id"]
        wanted = MapSet.new(ts_us_list)

        found =
          Elixir.Agent.get(__MODULE__, &Map.get(&1.messages, ch, []))
          |> Enum.filter(&MapSet.member?(wanted, &1["_ts_us"]))
          |> Map.new(fn m ->
            actor_kind = if m["bot_id"], do: "bot", else: "user"
            actor_id = m["user"] || m["bot_id"]

            {m["_ts_us"],
             %{
               "message_ts" => m["ts"],
               "thread_ts" => m["thread_ts"],
               "actor_kind" => actor_kind,
               "actor_id" => actor_id,
               "text" => m["text"] || "",
               "deleted" => m["deleted"] == true
             }}
          end)

        {:ok, found}
      end

      def thread_participation(_scope, actor_id, coords) do
        wanted = MapSet.new(coords)

        matched =
          Elixir.Agent.get(__MODULE__, & &1.messages)
          |> Enum.flat_map(fn {ch, msgs} ->
            msgs
            |> Enum.filter(fn m ->
              m["deleted"] != true and (m["user"] == actor_id or m["bot_id"] == actor_id)
            end)
            |> Enum.map(fn m -> {ch, m["thread_ts"] || m["ts"]} end)
          end)
          |> Enum.filter(&MapSet.member?(wanted, &1))
          |> Enum.uniq()

        {:ok, matched}
      end
    end

    defp mirror_msg(channel_id, ts_sec, user_id, text, opts \\ []) do
      ts = "#{ts_sec}.000100"

      base = %{
        "type" => "message",
        "channel" => channel_id,
        "ts" => ts,
        "user" => user_id,
        "text" => text,
        "_ts_us" => ts_sec * 1_000_000 + 100,
        "deleted" => false
      }

      base =
        if bot_id = Keyword.get(opts, :bot_id), do: Map.put(base, "bot_id", bot_id), else: base

      if thread_ts = Keyword.get(opts, :thread_ts),
        do: Map.put(base, "thread_ts", thread_ts),
        else: base
    end

    defp setup_real_slack_env(org, project, router_id, channel_id) do
      prev_mirror = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_mod)
      prev_reader = SystemsRuntime.get_env(:salix_im, :slack_message_mirror_reader_mod)
      prev_req_opts = SystemsRuntime.get_env(:salix_im, :slack_req_options)

      start_supervised!(E2EMirrorReader)
      SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, MirrorEnabledStub)
      SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, E2EMirrorReader)

      on_exit(fn ->
        if prev_mirror,
          do: SystemsRuntime.put_env(:salix_im, :slack_message_mirror_mod, prev_mirror),
          else: SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_mod)

        if prev_reader,
          do: SystemsRuntime.put_env(:salix_im, :slack_message_mirror_reader_mod, prev_reader),
          else: SystemsRuntime.delete_env(:salix_im, :slack_message_mirror_reader_mod)

        if prev_req_opts,
          do: SystemsRuntime.put_env(:salix_im, :slack_req_options, prev_req_opts),
          else: SystemsRuntime.delete_env(:salix_im, :slack_req_options)
      end)

      now_ms = SystemsClock.system_time(:millisecond)

      {:ok, _} =
        SalixStore.CasRecord.create(
          SalixStore.Keys.ctl_im_connect(project.salix_group_id, @connect),
          %{
            "id" => @connect,
            "connect_id" => @connect,
            "tenant_id" => org.salix_tenant_id,
            "group_id" => project.salix_group_id,
            "provider" => "slack",
            "workspace_id" => @workspace_id,
            "team_id" => @workspace_id,
            "workspace_url" => "https://acme.slack.com/",
            "bot_user_id" => "U_BOT_SELF",
            "bot_token" => "xoxb-real-e2e-token",
            "oauth_completed_at" => now_ms,
            "created_at" => now_ms,
            "updated_at" => now_ms
          }
        )

      {:ok, _} =
        SalixStore.SlackGroupTriage.upsert_source(%{
          tenant_id: org.salix_tenant_id,
          provider: "slack",
          connect_id: @connect,
          group_id: project.salix_group_id,
          router_agent_id: router_id,
          enabled: true
        })

      {:ok, _} =
        SalixStore.SlackGroupTriage.add_or_enable_chat(%{
          tenant_id: org.salix_tenant_id,
          provider: "slack",
          connect_id: @connect,
          chat_id: channel_id,
          group_id: project.salix_group_id,
          chat_name: "support-live"
        })

      :ok
    end

    defp start_slack_req_plug!(initial_state \\ %{}) do
      state_agent =
        start_supervised!(
          {Elixir.Agent,
           fn ->
             Map.merge(
               %{
                 calls: [],
                 posted_bodies: [],
                 user_restricted?: false,
                 post_status: 200,
                 post_body: %{"ok" => true, "channel" => "D_LEAD", "ts" => "1700099999.000100"}
               },
               initial_state
             )
           end},
          id: {:slack_req_plug, SystemsRuntime.Proc.unique_integer([:positive])}
        )

      plug = fn conn ->
        method = conn.request_path |> String.split("/") |> List.last()
        {:ok, raw_body, conn} = Plug.Conn.read_body(conn)

        Elixir.Agent.update(state_agent, fn s ->
          next_bodies =
            if method == "chat.postMessage",
              do: s.posted_bodies ++ [raw_body],
              else: s.posted_bodies

          %{s | calls: s.calls ++ [method], posted_bodies: next_bodies}
        end)

        state = Elixir.Agent.get(state_agent, & &1)

        {status, body} =
          case method do
            "users.info" ->
              {200,
               %{
                 "ok" => true,
                 "user" => %{
                   "id" => @lead_slack_id,
                   "team_id" => @workspace_id,
                   "is_restricted" => state.user_restricted?,
                   "is_ultra_restricted" => false,
                   "is_stranger" => false,
                   "deleted" => false
                 }
               }}

            "conversations.open" ->
              {200, %{"ok" => true, "channel" => %{"id" => "D_LEAD"}}}

            "chat.postMessage" ->
              {state.post_status, state.post_body}

            _other ->
              {200, %{"ok" => true}}
          end

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(status, Jason.encode!(body))
      end

      SystemsRuntime.put_env(:salix_im, :slack_req_options, plug: plug, retry: false)
      state_agent
    end

    test "real schedule fire -> verify -> classify_slack_user -> Req Plug DM -> next-day dedupe",
         %{org: org, project: project, router_id: router_id} do
      setup_real_slack_env(org, project, router_id, "C0E2E")
      plug_state = start_slack_req_plug!()

      now_sec = SystemsClock.system_time(:second)
      root_sec = now_sec - 1_200
      root_ts = "#{root_sec}.000100"
      dedupe_key = "slack:C0E2E:#{root_ts}"

      E2EMirrorReader.put_messages("C0E2E", [
        mirror_msg("C0E2E", root_sec, "U_CUSTOMER", "Billing invoice is stuck"),
        mirror_msg("C0E2E", root_sec + 60, "U_PEER", "I will check this today",
          thread_ts: root_ts
        )
      ])

      # Enable via lead DM
      assert %{"enabled" => true} =
               Jason.decode!(
                 Tool.call(
                   %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true},
                   lead_dm_ctx(org, project, router_id)
                 )
               )

      schedule_id = Operators.schedule_id(project, "digest")
      {:ok, schedule} = Schedules.get(schedule_id)
      mon_ms = DateTime.to_unix(~U[2027-01-04 18:00:00Z], :millisecond)

      SalixAgent.TestSupport.configure_platform_models!()
      RecordingLLM.set_owner(self())
      SystemsRuntime.put_env(:salix_agent, :llm, RecordingLLM)

      SalixAgent.LLM.Mock.script([
        {:assistant, "",
         [
           %{
             id: "tc_e2e_send",
             name: "call",
             args: %{
               "tool" => "swarm.slack_lead_briefing",
               "params" => %{
                 "action" => "send",
                 "connect_id" => @connect,
                 "items" => [
                   %{
                     "kind" => "commitment",
                     "dedupe_key" => dedupe_key,
                     "summary" => "Peer committed to check stuck billing invoice"
                   }
                 ]
               }
             }
           }
         ]},
        {:final, "Waiting."},
        {:final, "Done."}
      ])

      assert {:ok, _} = Schedules.fire(schedule, mon_ms, now: mon_ms)

      all_text =
        collect_llm_text_until(
          fn text ->
            text =~ "delivered_count" or
              text =~ "swarm.slack_lead_briefing failed" or
              text =~ "swarm.slack_lead_briefing refused"
          end,
          4
        )

      assert all_text =~ "delivered_count"
      calls = Elixir.Agent.get(plug_state, & &1.calls)
      assert "users.info" in calls
      assert "conversations.open" in calls
      assert "chat.postMessage" in calls

      # Next day (Tuesday) with same unchanged thread -> skipped_duplicate, 0 new DMs
      tue_ms = DateTime.to_unix(~U[2027-01-05 18:00:00Z], :millisecond)
      {:ok, tue_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, tue_ms)

      assert {:ok, %{"status" => "skipped_duplicate", "delivered_count" => 0}} =
               DigestBriefing.send_briefing(%{
                 "mode" => "digest_schedule",
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => router_id,
                 "connect_id" => @connect,
                 "digest_origin" => tue_origin,
                 "items" => [
                   %{
                     "kind" => "commitment",
                     "dedupe_key" => dedupe_key,
                     "summary" => "Unchanged item next day"
                   }
                 ]
               })

      assert Enum.count(Elixir.Agent.get(plug_state, & &1.calls), &(&1 == "chat.postMessage")) ==
               1
    end

    test "guest/non-internal lead blocked on auto & manual paths with 0 open/post calls",
         %{org: org, project: project, router_id: router_id} do
      setup_real_slack_env(org, project, router_id, "C0GUEST")
      plug_state = start_slack_req_plug!(%{user_restricted?: true})

      now_sec = SystemsClock.system_time(:second)
      root_sec = now_sec - 900
      dedupe_key = "slack:C0GUEST:#{root_sec}.000100"

      E2EMirrorReader.put_messages("C0GUEST", [
        mirror_msg("C0GUEST", root_sec, "U_ASK", "Need help")
      ])

      assert %{"enabled" => true} =
               Jason.decode!(
                 Tool.call(
                   %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true},
                   lead_dm_ctx(org, project, router_id)
                 )
               )

      schedule_id = Operators.schedule_id(project, "digest")
      {:ok, schedule} = Schedules.get(schedule_id)
      mon_ms = DateTime.to_unix(~U[2027-01-04 18:00:00Z], :millisecond)
      {:ok, mon_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, mon_ms)

      item = %{
        "kind" => "commitment",
        "dedupe_key" => dedupe_key,
        "summary" => "Check guest block"
      }

      assert {:error, :lead_not_internal} =
               DigestBriefing.send_briefing(%{
                 "mode" => "digest_schedule",
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => router_id,
                 "connect_id" => @connect,
                 "digest_origin" => mon_origin,
                 "items" => [item]
               })

      assert {:error, :lead_not_internal} =
               DigestBriefing.send_briefing(%{
                 "mode" => "manual_lead",
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => router_id,
                 "connect_id" => @connect,
                 "requester_principal" => "provider_user|#{@connect}|#{@lead_slack_id}",
                 "items" => [item]
               })

      calls = Elixir.Agent.get(plug_state, & &1.calls)
      assert "users.info" in calls
      refute "conversations.open" in calls
      refute "chat.postMessage" in calls
    end

    test "HTTP 504 cross-day pending_verification, 4xx retry, receipt read/write errors",
         %{org: org, project: project, router_id: router_id} do
      setup_real_slack_env(org, project, router_id, "C0HTTP")
      plug_state = start_slack_req_plug!(%{post_status: 504, post_body: %{"ok" => false}})

      now_sec = SystemsClock.system_time(:second)
      t_504 = now_sec - 1_500
      t_400 = now_sec - 1_200
      t_manual = now_sec - 900
      key_504 = "slack:C0HTTP:#{t_504}.000100"
      key_400 = "slack:C0HTTP:#{t_400}.000100"
      key_manual = "slack:C0HTTP:#{t_manual}.000100"

      E2EMirrorReader.put_messages("C0HTTP", [
        mirror_msg("C0HTTP", t_504, "U_A", "504 item"),
        mirror_msg("C0HTTP", t_400, "U_B", "400 item"),
        mirror_msg("C0HTTP", t_manual, "U_C", "Manual receipt failure item")
      ])

      assert %{"enabled" => true} =
               Jason.decode!(
                 Tool.call(
                   %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true},
                   lead_dm_ctx(org, project, router_id)
                 )
               )

      schedule_id = Operators.schedule_id(project, "digest")
      {:ok, schedule} = Schedules.get(schedule_id)
      mon_ms = DateTime.to_unix(~U[2027-01-04 18:00:00Z], :millisecond)
      tue_ms = DateTime.to_unix(~U[2027-01-05 18:00:00Z], :millisecond)
      {:ok, mon_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, mon_ms)
      {:ok, tue_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, tue_ms)

      # 1. HTTP 504 on Monday -> structured {:ambiguous, _} -> pending_verification
      assert {:error, :pending_verification} =
               DigestBriefing.send_briefing(%{
                 "mode" => "digest_schedule",
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => router_id,
                 "connect_id" => @connect,
                 "digest_origin" => mon_origin,
                 "items" => [
                   %{"kind" => "commitment", "dedupe_key" => key_504, "summary" => "504 item"}
                 ]
               })

      # 2. Switch Plug to 200 OK and try the SAME item on Tuesday (different local date!) ->
      #    cross-day pending_verification lock still blocks blind resend!
      Elixir.Agent.update(
        plug_state,
        &%{
          &1
          | post_status: 200,
            post_body: %{"ok" => true, "channel" => "D_LEAD", "ts" => "1700099999.000200"}
        }
      )

      assert {:error, :pending_verification} =
               DigestBriefing.send_briefing(%{
                 "mode" => "digest_schedule",
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => router_id,
                 "connect_id" => @connect,
                 "digest_origin" => tue_origin,
                 "items" => [
                   %{
                     "kind" => "commitment",
                     "dedupe_key" => key_504,
                     "summary" => "504 item retry"
                   }
                 ]
               })

      # 3. Explicit 4xx failure on Tuesday with a different item -> rolls back pending & allows retry
      Elixir.Agent.update(
        plug_state,
        &%{&1 | post_status: 400, post_body: %{"ok" => false, "error" => "channel_not_found"}}
      )

      tue_400_req = %{
        "mode" => "digest_schedule",
        "tenant_id" => org.salix_tenant_id,
        "group_id" => project.salix_group_id,
        "agent_id" => router_id,
        "connect_id" => @connect,
        "digest_origin" => tue_origin,
        "items" => [
          %{"kind" => "commitment", "dedupe_key" => key_400, "summary" => "400 retryable item"}
        ]
      }

      assert {:error, _reason} = DigestBriefing.send_briefing(tue_400_req)

      Elixir.Agent.update(
        plug_state,
        &%{
          &1
          | post_status: 200,
            post_body: %{"ok" => true, "channel" => "D_LEAD", "ts" => "1700099999.000300"}
        }
      )

      assert {:ok, %{"status" => "delivered", "delivered_count" => 1}} =
               DigestBriefing.send_briefing(tue_400_req)

      # 4. Receipt read error aborts send with 0 extra DMs
      before_posts =
        Enum.count(Elixir.Agent.get(plug_state, & &1.calls), &(&1 == "chat.postMessage"))

      assert {:error, {:receipt_read_failed, :s3_unavailable}} =
               DigestBriefing.send_briefing(
                 %{
                   "mode" => "manual_lead",
                   "tenant_id" => org.salix_tenant_id,
                   "group_id" => project.salix_group_id,
                   "agent_id" => router_id,
                   "connect_id" => @connect,
                   "requester_principal" => "provider_user|#{@connect}|#{@lead_slack_id}",
                   "items" => [
                     %{
                       "kind" => "commitment",
                       "dedupe_key" => key_manual,
                       "summary" => "Should abort"
                     }
                   ]
                 },
                 receipt_reader: fn _g, _c ->
                   {:error, {:receipt_read_failed, :s3_unavailable}}
                 end
               )

      assert Enum.count(Elixir.Agent.get(plug_state, & &1.calls), &(&1 == "chat.postMessage")) ==
               before_posts

      # 5. manual_lead receipt write failure returns :pending_verification (never ignored)
      assert {:error, :pending_verification} =
               DigestBriefing.send_briefing(
                 %{
                   "mode" => "manual_lead",
                   "tenant_id" => org.salix_tenant_id,
                   "group_id" => project.salix_group_id,
                   "agent_id" => router_id,
                   "connect_id" => @connect,
                   "requester_principal" => "provider_user|#{@connect}|#{@lead_slack_id}",
                   "items" => [
                     %{
                       "kind" => "commitment",
                       "dedupe_key" => key_manual,
                       "summary" => "Manual receipt fail"
                     }
                   ]
                 },
                 receipt_writer: fn _g, _c, _w, _items -> {:error, :s3_down} end
               )
    end

    test "narrowed private-chat mixed activation and post-snapshot handled race are rejected",
         %{org: org, project: project, router_id: router_id} do
      setup_real_slack_env(org, project, router_id, "C0RACE")
      _plug_state = start_slack_req_plug!()

      # 1. Narrowed trusted_origins (1 lead DM) but activation_source_message_ids has 2 sources -> mixed_activation
      narrowed_mixed_ctx =
        lead_dm_ctx(org, project, router_id)
        |> Map.put(:activation_source_message_ids, [
          "slack:#{@connect}:1700000000.000100",
          "slack:#{@connect}:1700000001.000100"
        ])

      assert_raise RuntimeError, ~r/mixed_activation/, fn ->
        Tool.call(
          %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true},
          narrowed_mixed_ctx
        )
      end

      # 2. Thread handled by self_bot after snapshot -> rejected as :no_eligible_items
      now_sec = SystemsClock.system_time(:second)
      t_race = now_sec - 800
      root_ts = "#{t_race}.000100"
      dedupe_key = "slack:C0RACE:#{root_ts}"

      E2EMirrorReader.put_messages("C0RACE", [
        mirror_msg("C0RACE", t_race, "U_ASK", "Can someone check?"),
        mirror_msg("C0RACE", t_race + 30, "U_BOT_SELF", "Already handled by bot!",
          bot_id: "B_SELF",
          thread_ts: root_ts
        )
      ])

      assert {:error, :no_eligible_items} =
               DigestBriefing.send_briefing(%{
                 "mode" => "manual_lead",
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => router_id,
                 "connect_id" => @connect,
                 "requester_principal" => "provider_user|#{@connect}|#{@lead_slack_id}",
                 "items" => [
                   %{
                     "kind" => "commitment",
                     "dedupe_key" => dedupe_key,
                     "summary" => "Now handled"
                   }
                 ]
               })
    end

    test "interleaved CAS dedupe, older last_ts monotonicity, and 500 pending lock cap",
         %{org: org, project: project, router_id: router_id} do
      setup_real_slack_env(org, project, router_id, "C0CAS")
      plug_state = start_slack_req_plug!()

      now_sec = SystemsClock.system_time(:second)
      t_race = now_sec - 1_200
      t_other = now_sec - 900
      key_race = "slack:C0CAS:#{t_race}.000100"
      key_other = "slack:C0CAS:#{t_other}.000100"

      E2EMirrorReader.put_messages("C0CAS", [
        mirror_msg("C0CAS", t_race, "U_A", "Interleaved item"),
        mirror_msg("C0CAS", t_other, "U_B", "Fresh Tuesday item")
      ])

      assert %{"enabled" => true} =
               Jason.decode!(
                 Tool.call(
                   %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true},
                   lead_dm_ctx(org, project, router_id)
                 )
               )

      schedule_id = Operators.schedule_id(project, "digest")
      {:ok, schedule} = Schedules.get(schedule_id)
      mon_ms = DateTime.to_unix(~U[2027-01-04 18:00:00Z], :millisecond)
      tue_ms = DateTime.to_unix(~U[2027-01-05 18:00:00Z], :millisecond)
      {:ok, mon_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, mon_ms)
      {:ok, tue_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, tue_ms)

      item_race = %{"kind" => "commitment", "dedupe_key" => key_race, "summary" => "Race item"}

      # 1. Interleaved concurrent dedupe: A completes before B's atomic receipt claim.
      #    B returns skipped_duplicate, sends 0 extra DMs, and does NOT consume Tuesday's slot.
      mon_req = %{
        "mode" => "digest_schedule",
        "tenant_id" => org.salix_tenant_id,
        "group_id" => project.salix_group_id,
        "agent_id" => router_id,
        "connect_id" => @connect,
        "digest_origin" => mon_origin,
        "items" => [item_race]
      }

      tue_req = Map.put(mon_req, "digest_origin", tue_origin)

      assert {:ok, %{"status" => "skipped_duplicate", "delivered_count" => 0}} =
               DigestBriefing.send_briefing(
                 tue_req,
                 before_receipt_claim: fn ->
                   assert {:ok, %{"status" => "delivered", "delivered_count" => 1}} =
                            DigestBriefing.send_briefing(mon_req)
                 end
               )

      assert Enum.count(Elixir.Agent.get(plug_state, & &1.calls), &(&1 == "chat.postMessage")) ==
               1

      # Tuesday's daily slot was NOT consumed by the duplicate -> fresh item on Tuesday succeeds!
      assert {:ok, %{"status" => "delivered", "delivered_count" => 1}} =
               DigestBriefing.send_briefing(%{
                 "mode" => "digest_schedule",
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => router_id,
                 "connect_id" => @connect,
                 "digest_origin" => tue_origin,
                 "items" => [
                   %{"kind" => "commitment", "dedupe_key" => key_other, "summary" => "Tue fresh"}
                 ]
               })

      assert Enum.count(Elixir.Agent.get(plug_state, & &1.calls), &(&1 == "chat.postMessage")) ==
               2

      # 2. Older last_ts replay: recorded at T2, replay with T1 < T2 returns skipped_duplicate
      #    and keeps receipt at T2.
      t2 = "#{t_race + 500}.000100"
      t1 = "#{t_race + 100}.000100"
      receipt_key = "ctl/operator_digest_briefing/#{project.salix_group_id}/#{@connect}/receipts"
      entry_key = "#{@connect}:#{@workspace_id}:#{key_race}"

      {:ok, _} =
        SalixStore.CasRecord.update(receipt_key, fn current ->
          entries = Map.get(current || %{}, "entries", %{})

          Map.put(
            current || %{},
            "entries",
            Map.put(entries, entry_key, %{
              "status" => "delivered",
              "last_ts" => t2,
              "prev_delivered_ts" => nil,
              "updated_at_ms" => SystemsClock.system_time(:millisecond)
            })
          )
        end)

      assert {:ok, %{"status" => "skipped_duplicate", "delivered_count" => 0}} =
               DigestBriefing.send_briefing(
                 %{
                   "mode" => "manual_lead",
                   "tenant_id" => org.salix_tenant_id,
                   "group_id" => project.salix_group_id,
                   "agent_id" => router_id,
                   "connect_id" => @connect,
                   "requester_principal" => "provider_user|#{@connect}|#{@lead_slack_id}",
                   "items" => [item_race]
                 },
                 verifier: fn _c, _items ->
                   {:ok,
                    [
                      %{
                        "kind" => "commitment",
                        "dedupe_key" => key_race,
                        "verified_last_ts" => t1,
                        "summary" => "Older replay",
                        "needs_verification" => true,
                        "permalink" => "https://acme.slack.com/archives/C0CAS/p1"
                      }
                    ], false}
                 end
               )

      {:ok, %{"entries" => after_older}} = SalixStore.CasRecord.get(receipt_key)
      assert after_older[entry_key]["last_ts"] == t2

      # 3. 500 pending_verification locks + 1 new item -> :receipt_capacity_exceeded,
      #    all 500 pending locks preserved intact, 0 extra Slack sends.
      pending_500 =
        Map.new(1..500, fn i ->
          {"#{@connect}:#{@workspace_id}:slack:C0CAS:#{1_700_000_000 + i}.000100",
           %{
             "status" => "pending_verification",
             "last_ts" => "#{1_700_000_000 + i}.000100",
             "prev_delivered_ts" => nil,
             "updated_at_ms" => 1_700_000_000_000 + i
           }}
        end)

      {:ok, _} =
        SalixStore.CasRecord.update(receipt_key, fn _current ->
          %{"entries" => pending_500, "updated_at_ms" => SystemsClock.system_time(:millisecond)}
        end)

      wed_ms = DateTime.to_unix(~U[2027-01-06 18:00:00Z], :millisecond)
      {:ok, wed_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, wed_ms)

      posts_before =
        Enum.count(Elixir.Agent.get(plug_state, & &1.calls), &(&1 == "chat.postMessage"))

      assert {:error, :receipt_capacity_exceeded} =
               DigestBriefing.send_briefing(%{
                 "mode" => "digest_schedule",
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => router_id,
                 "connect_id" => @connect,
                 "digest_origin" => wed_origin,
                 "items" => [
                   %{"kind" => "commitment", "dedupe_key" => key_race, "summary" => "501st item"}
                 ]
               })

      assert Enum.count(Elixir.Agent.get(plug_state, & &1.calls), &(&1 == "chat.postMessage")) ==
               posts_before

      {:ok, %{"entries" => preserved}} = SalixStore.CasRecord.get(receipt_key)
      assert map_size(preserved) == 500
      assert Map.keys(preserved) |> MapSet.new() == Map.keys(pending_500) |> MapSet.new()
    end

    test "cross-instance pending lock K is never resent or rolled back when mixed with fresh item L",
         %{org: org, project: project, router_id: router_id} do
      setup_real_slack_env(org, project, router_id, "C0NONCE")
      plug_state = start_slack_req_plug!()

      now_sec = SystemsClock.system_time(:second)
      t_k = now_sec - 1_500
      t_l1 = now_sec - 1_200
      t_l2 = now_sec - 900
      key_k = "slack:C0NONCE:#{t_k}.000100"
      key_l1 = "slack:C0NONCE:#{t_l1}.000100"
      key_l2 = "slack:C0NONCE:#{t_l2}.000100"

      E2EMirrorReader.put_messages("C0NONCE", [
        mirror_msg("C0NONCE", t_k, "U_K", "Legacy pending item K"),
        mirror_msg("C0NONCE", t_l1, "U_L1", "Fresh item L1"),
        mirror_msg("C0NONCE", t_l2, "U_L2", "Fresh item L2")
      ])

      assert %{"enabled" => true} =
               Jason.decode!(
                 Tool.call(
                   %{"action" => "set_enabled", "connect_id" => @connect, "enabled" => true},
                   lead_dm_ctx(org, project, router_id)
                 )
               )

      receipt_key = "ctl/operator_digest_briefing/#{project.salix_group_id}/#{@connect}/receipts"
      entry_k = "#{@connect}:#{@workspace_id}:#{key_k}"
      entry_l2 = "#{@connect}:#{@workspace_id}:#{key_l2}"

      legacy_pending_k = %{
        "status" => "pending_verification",
        "last_ts" => "#{t_k}.000100",
        "prev_delivered_ts" => nil,
        "claim_nonce" => "bn_1",
        "updated_at_ms" => 1_700_000_000_001
      }

      {:ok, _} =
        SalixStore.CasRecord.update(receipt_key, fn _current ->
          %{
            "entries" => %{entry_k => legacy_pending_k},
            "updated_at_ms" => SystemsClock.system_time(:millisecond)
          }
        end)

      schedule_id = Operators.schedule_id(project, "digest")
      {:ok, schedule} = Schedules.get(schedule_id)
      mon_ms = DateTime.to_unix(~U[2027-01-04 18:00:00Z], :millisecond)
      {:ok, mon_origin} = DigestBriefing.seal_schedule(schedule_id, schedule, mon_ms)

      # Scenario A (normal delivery): mixed [K, L1] sends ONLY L1; K stays untouched.
      assert {:ok, %{"status" => "delivered", "delivered_count" => 1}} =
               DigestBriefing.send_briefing(%{
                 "mode" => "digest_schedule",
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => router_id,
                 "connect_id" => @connect,
                 "digest_origin" => mon_origin,
                 "items" => [
                   %{"kind" => "commitment", "dedupe_key" => key_k, "summary" => "SECRET_K_ITEM"},
                   %{"kind" => "commitment", "dedupe_key" => key_l1, "summary" => "FRESH_L1_ITEM"}
                 ]
               })

      [posted_body] = Elixir.Agent.get(plug_state, & &1.posted_bodies)
      assert posted_body =~ "FRESH_L1_ITEM"
      refute posted_body =~ "SECRET_K_ITEM"

      {:ok, %{"entries" => after_a}} = SalixStore.CasRecord.get(receipt_key)
      assert after_a[entry_k] == legacy_pending_k

      # Scenario B (daily quota already used -> :already_delivered_today triggers rollback):
      # mixed [K, L2] rolls back ONLY L2 and leaves legacy pending lock K intact.
      assert {:error, :already_delivered_today} =
               DigestBriefing.send_briefing(%{
                 "mode" => "digest_schedule",
                 "tenant_id" => org.salix_tenant_id,
                 "group_id" => project.salix_group_id,
                 "agent_id" => router_id,
                 "connect_id" => @connect,
                 "digest_origin" => mon_origin,
                 "items" => [
                   %{"kind" => "commitment", "dedupe_key" => key_k, "summary" => "SECRET_K_ITEM"},
                   %{"kind" => "commitment", "dedupe_key" => key_l2, "summary" => "FRESH_L2_ITEM"}
                 ]
               })

      {:ok, %{"entries" => after_b}} = SalixStore.CasRecord.get(receipt_key)
      assert after_b[entry_k] == legacy_pending_k
      refute Map.has_key?(after_b, entry_l2)
    end
  end

  defp with_erpc(fun) do
    prev = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Erpc)

    try do
      fun.()
    after
      SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, prev)
    end
  end

  defp collect_llm_text_until(pred, remaining_turns, acc \\ "")
  defp collect_llm_text_until(_pred, 0, acc), do: acc

  defp collect_llm_text_until(pred, remaining_turns, acc) do
    messages =
      receive do
        {:recording_llm_messages, msgs} -> msgs
      end

    text =
      messages
      |> Enum.map_join("\n", fn m ->
        content = Map.get(m, :content) || Map.get(m, "content") || ""
        if is_binary(content), do: content, else: inspect(content)
      end)

    combined = acc <> "\n" <> text

    if pred.(combined) do
      combined
    else
      collect_llm_text_until(pred, remaining_turns - 1, combined)
    end
  end
end
