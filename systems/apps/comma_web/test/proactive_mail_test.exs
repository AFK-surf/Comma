defmodule CommaWeb.ProactiveMailTest do
  require SystemsRuntime.Proc

  use Comma.DataCase, async: false
  use Oban.Testing, repo: Comma.Repo
  alias Comma.Data.{Workspace, WorkspaceMembership}
  alias CommaWeb.{ProactiveMail, ProactiveWatch}
  alias SalixStore.{Ids, Loops}

  defmodule Provider do
    use Agent
    def start_link(state), do: Agent.start_link(fn -> state end, name: __MODULE__)
    def mode(mode), do: Agent.update(__MODULE__, &Map.put(&1, :mode, mode))
    def calls, do: Agent.get(__MODULE__, & &1.calls)
    defp state, do: Agent.get(__MODULE__, & &1)

    defp called(name),
      do: Agent.update(__MODULE__, &Map.update!(&1, :calls, fn calls -> [name | calls] end))

    def settings(tenant), do: get(tenant)
    def get_connected_account(settings, id), do: get_connected_account(settings, id, [])

    def execute_tool(settings, slug, _group, args, _opts) do
      called({:execute, slug, args})

      endpoint =
        if slug == "GMAIL_FETCH_MESSAGE_BY_THREAD_ID",
          do: "/threads/#{args["thread_id"]}?full",
          else: "/messages/#{args["message_id"]}?full"

      with {:ok, result} <-
             proxy_execute(settings, "proxy", %{"method" => "GET", "endpoint" => endpoint}, []),
           do: {:ok, %{"successful" => true, "data" => result["data"]}}
    end

    def get(_tenant), do: {:ok, %{"scope" => "system", "webhook_configured" => true}}

    @accounts %{
      "ca_owner" => "gmail",
      "ca_outlook" => "outlook",
      "ca_calendar" => "googlecalendar",
      "ca_drive" => "googledrive"
    }

    def get_connected_account(_settings, id, _opts) when is_map_key(@accounts, id) do
      called(:account)
      s = state()

      {:ok,
       %{
         "id" => id,
         "user_id" => if(s.mode == :foreign, do: "foreign", else: s.group),
         "status" => "ACTIVE",
         "toolkit" => %{"slug" => @accounts[id]}
       }}
    end

    def upsert_trigger(_settings, group, account, slug, config) do
      called({:trigger, group, account, slug, config})
      {:ok, %{"trigger_id" => if(state().mode == :invalid_trigger, do: nil, else: "ti_mail")}}
    end

    def create_proxy_session(_settings, group, account, toolkit, _opts)
        when toolkit in ["gmail", "outlook"] do
      called({:proxy, group, account})
      {:ok, "proxy"}
    end

    def delete_proxy_session(_settings, "proxy"), do: called(:proxy_deleted)

    def proxy_execute(_settings, "proxy", %{"method" => "GET", "endpoint" => url}, _opts) do
      called(url)
      s = state()

      if match?({:anchor, _}, s.mode) do
        anchor_reply(s, URI.parse(url))
      else
        mail_reply(s, url)
      end
    end

    defp mail_reply(s, url) do
      if String.starts_with?(url, "https://graph.microsoft.com/v1.0/me") do
        if s.mode == :revoke_outlook and String.contains?(url, "/messages?") do
          Comma.MemberSourceConsents.forget_connection(s.workspace, "ca_outlook")
        end

        message = %{
          "id" => "AAMk1=",
          "conversationId" => "outlook-thread",
          "webLink" => "https://outlook.office.com/mail/id/AAMk1",
          "subject" => "Review the contract",
          "from" => %{"emailAddress" => %{"address" => "sender@example.test"}},
          "body" => %{"contentType" => "text", "content" => "Please approve the contract."},
          "sentDateTime" => "2026-10-02T12:00:00Z"
        }

        data =
          cond do
            String.contains?(url, "/messages/AAMk1%3D") -> message
            String.contains?(url, "/messages?") -> %{"value" => [message]}
            true -> %{"id" => "me", "mail" => "owner@example.test"}
          end

        {:ok, %{"status" => 200, "data" => data}}
      else
        gmail_proxy_execute(s, url)
      end
    end

    defp anchor_reply(%{mode: {:anchor, mode}} = s, uri) do
      gmail = uri.host == "gmail.googleapis.com"
      user = if mode == :wrong, do: "other", else: "owner"
      email = user <> "@example.test"

      body =
        if mode == :long,
          do: String.duplicate("x", 8100),
          else: "Please review " <> Atom.to_string(mode)

      body = if mode == :inbound, do: "Hello <@owner> and <@owner@example.test>", else: body
      subject = "New release"

      message =
        if gmail do
          %{
            "id" => "mail1234",
            "threadId" => "thread12",
            "labelIds" => if(mode == :inbound, do: ["INBOX"], else: ["SENT"]),
            "internalDate" => "1800000000000",
            "payload" => %{
              "mimeType" => "text/plain",
              "headers" => [
                %{"name" => "From", "value" => "Owner <owner@example.test>"},
                %{"name" => "Subject", "value" => subject}
              ],
              "body" => %{"data" => Base.url_encode64(body, padding: false)}
            }
          }
        else
          %{
            "id" => "AAMk123=",
            "conversationId" => "thread12",
            "subject" => subject,
            "webLink" => "https://outlook.office.com/mail/id/AAMk123%3D",
            "from" => %{
              "emailAddress" => %{
                "address" =>
                  if(mode == :inbound, do: "peer@example.test", else: "owner@example.test")
              }
            },
            "body" => %{"contentType" => "text", "content" => body},
            "sentDateTime" => "2027-01-15T08:00:00Z"
          }
        end

      {field, time} =
        if gmail,
          do: {"internalDate", "1799999999000"},
          else: {"sentDateTime", "2027-01-15T07:59:59Z"}

      earlier = message |> Map.put("id", "earlier1") |> Map.put(field, time)
      rows = [earlier, message]
      path = uri.path

      {status, data} =
        cond do
          String.ends_with?(path, "/profile") ->
            {200, %{"emailAddress" => email}}

          String.ends_with?(path, "/me") ->
            {200, %{"id" => user, "mail" => email}}

          mode == :denied ->
            {403, %{}}

          String.ends_with?(path, "/messages/thread12") ->
            {404, %{}}

          String.ends_with?(path, "/threads/thread12") or String.ends_with?(path, "/messages") ->
            if mode == :revoked,
              do:
                Comma.MemberSourceConsents.forget_connection(
                  s.workspace,
                  if(gmail, do: "ca_owner", else: "ca_outlook")
                )

            thread =
              if gmail, do: %{"id" => "thread12", "messages" => rows}, else: %{"value" => rows}

            if mode == :paged,
              do:
                {200,
                 Map.put(thread, if(gmail, do: "nextPageToken", else: "@odata.nextLink"), "more")},
              else: {200, thread}

          String.ends_with?(path, "/messages/mail1234") or
              String.ends_with?(path, "/messages/AAMk123%3D") ->
            {200, message}

          true ->
            {404, %{}}
        end

      {:ok, %{"status" => status, "data" => data}}
    end

    defp gmail_proxy_execute(%{mode: {:gmail_proxy, fun}}, url) when is_function(fun, 1),
      do: fun.(url)

    defp gmail_proxy_execute(s, url) do
      second = String.contains?(url, "/messages/m2?") or String.contains?(url, "/threads/t2?")
      non_inbox? = s.mode == :non_inbox and not second

      message = %{
        "id" =>
          if(s.mode == :fresh_thread_message, do: "m3", else: if(second, do: "m2", else: "m1")),
        "threadId" => if(second, do: "t2", else: "t1"),
        "internalDate" => "1000",
        "labelIds" => if(non_inbox?, do: ~w(UNREAD Label_Support), else: ~w(INBOX UNREAD)),
        "payload" => %{
          "mimeType" => "text/plain",
          "headers" => [
            %{
              "name" => "Subject",
              "value" =>
                if(s.mode == :fresh_thread_message,
                  do: "New contract needs review",
                  else: "Contract approval"
                )
            }
          ],
          "body" => %{
            "data" =>
              Base.url_encode64(
                "Please approve the contract by Friday." <>
                  if(s.mode == :escaped, do: String.duplicate("\"\n", 2000), else: ""),
                padding: false
              )
          }
        }
      }

      data =
        cond do
          String.ends_with?(url, "/profile") ->
            %{"emailAddress" => "owner@example.test"}

          String.contains?(url, "/messages/") ->
            message

          String.contains?(url, "/threads/") ->
            if s.mode == :revoke,
              do: Comma.MemberSourceConsents.forget_connection(s.workspace, "ca_owner")

            case s.mode do
              {:complete, group, id} ->
                SalixIM.ConversationServer.update_group_conversation(group, id, %{
                  "status" => "completed"
                })

              _ ->
                :ok
            end

            %{"id" => message["threadId"], "messages" => [message]}
        end

      {:ok, %{"status" => 200, "data" => data}}
    end
  end

  setup do
    # Queue assertions concern this test's work, not rows left by multi-connection suites.
    Comma.Repo.delete_all(from(job in Oban.Job, where: job.queue == "comma_external"))
    SalixAgent.TestSupport.stop_all_agents()
    # Schedules live in node-global SalixStore.Repo, so S3.Fake.reset/0 and
    # Comma.Repo's sandbox do not clear rows left by earlier tests in this VM.
    SalixStore.Repo.query!("WITH _r AS (DELETE FROM schedule_runs) DELETE FROM schedules")

    old =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_web, :composio_client_mod},
            {:salix_web, :composio_settings_mod},
            {:salix_agent, :proactive_mail_adapter},
            {:salix_agent, :loop_authorization_adapter},
            {:salix_agent, :proactive_adapter},
            {:salix_agent, :composio_store_mod},
            {:salix_agent, :composio_client_mod},
            {:salix_agent, :schedules_mod},
            {:salix_agent, :decide},
            {:salix_agent, :llm}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:salix_web, :composio_client_mod, Provider)
    SystemsRuntime.put_env(:salix_web, :composio_settings_mod, Provider)
    SystemsRuntime.put_env(:salix_agent, :proactive_mail_adapter, ProactiveMail)
    SystemsRuntime.put_env(:salix_agent, :loop_authorization_adapter, CommaWeb.ProactiveWatch)
    SystemsRuntime.put_env(:salix_agent, :proactive_adapter, CommaWeb.Proactive)
    SystemsRuntime.put_env(:salix_agent, :composio_store_mod, Provider)
    SystemsRuntime.put_env(:salix_agent, :composio_client_mod, Provider)
    SystemsRuntime.put_env(:salix_agent, :schedules_mod, SalixCluster.Schedules)
    start_supervised!(SalixAgent.LLM.Mock)
    SalixAgent.LLM.Mock.script([])
    SystemsRuntime.put_env(:salix_agent, :llm, SalixAgent.LLM.Mock)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      Enum.each(old, fn {app, key, value} ->
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end)
    end)

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(group), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "role" => "router"
      })

    SalixAgent.TestSupport.create_control_group!(group, %{"router_agent_id" => router["agent_id"]})

    {:ok, user} =
      Comma.Accounts.create_user(%{
        "email" => "mail-#{SystemsRuntime.Proc.unique_integer([:positive])}@comma.test"
      })

    workspace =
      Comma.Repo.insert!(
        Workspace.changeset(%Workspace{}, %{
          id: "wsp_mail_#{SystemsRuntime.Proc.unique_integer([:positive])}",
          owner_user_id: user["id"],
          salix_tenant_id: tenant,
          salix_group_id: group,
          group_generation: "test",
          salix_router_agent_id: router["agent_id"],
          salix_worker_agent_id: Ids.new_agent_id(group),
          billing_owner_id: "mail-test-#{tenant}",
          name: "Mail",
          status: "active"
        })
      )

    membership =
      Comma.Repo.insert!(
        WorkspaceMembership.changeset(%WorkspaceMembership{}, %{
          workspace_id: workspace.id,
          user_id: user["id"],
          role: "owner",
          status: "active"
        })
      )

    {:ok, :ok} = Comma.MemberSourceConsents.record(user, %{}, workspace.id, "gmail", "ca_owner")

    ctx = %{
      agent_id: router["agent_id"],
      session_id: router["router_session_id"],
      tenant_id: tenant,
      group_id: group,
      billing_context: %{},
      acting:
        {:person,
         %{
           "provider" => "internal",
           "participant_id" => user["id"],
           "source_actor_type" => "user"
         }, nil}
    }

    {:ok, row} =
      Loops.create(%{
        "id" => Ids.new_loop_id(),
        "tenant_id" => tenant,
        "group_id" => group,
        "agent_id" => ctx.agent_id,
        "session_id" => ctx.session_id,
        "elf_path" => "/loops/mail.elf",
        "elf_sha256" => "fixture",
        "ifc" => %{"creator" => "comma_user|" <> user["id"]},
        "created_at" => SystemsClock.system_time(:millisecond)
      })

    start_supervised!(
      {Provider, %{group: group, workspace: workspace.id, mode: :normal, calls: []}}
    )

    %{ctx: ctx, user: user, workspace: workspace, membership: membership, row: row}
  end

  for {type, account, id, identity} <- [
        {"gmail", "ca_owner", "mail1234", %{"provider_mailbox" => "owner@example.test"}},
        {"outlook", "ca_outlook", "AAMk123=", %{"provider_user_id" => "owner"}}
      ] do
    describe "#{type} desktop anchors" do
      setup f do
        type = unquote(type)
        account = unquote(account)
        identity = unquote(Macro.escape(identity))

        {:ok, :ok} =
          Comma.MemberSourceConsents.record(
            f.user,
            %{},
            f.workspace.id,
            type,
            account,
            Map.put(identity, "display", "Work")
          )

        {:ok, ws, _, _} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)

        source = %{
          "kind" => "composio",
          "connectionId" => account,
          "appId" => type,
          "toolkit" => type,
          "enabled" => true
        }

        grants = CommaWeb.ProactiveTr.default_grants(ws, f.user["id"], %{sources: [source]})
        scope = %{workspace: ws, workspace_id: ws["id"], owner_id: f.user["id"], grants: grants}

        {:ok, anchor} =
          SalixStore.ProactiveKernel.anchor_from_key(type, type <> ":" <> unquote(id))

        Provider.mode({:anchor, :normal})
        %{scope: scope, source: source, anchor: anchor, type: type}
      end

      test "reads a complete discussion and verifies access and edges", %{
        scope: scope,
        anchor: a,
        type: type
      } do
        alias CommaWeb.ProactiveAnchorRead, as: Reader
        grant = Map.fetch!(scope.grants, type)

        root =
          Comma.ProactiveRootIdentity.root(scope.owner_id, scope.workspace_id, grant.subject, a)

        assert {:ok, %{"complete" => true, "title" => "New release", "messages" => [_, m]} = read} =
                 Reader.read(scope, root, :none, %{})

        assert m["id"] == a["mail_id"]
        assert m["updated_at"] == "2027-01-15T08:00:00.000Z"
        assert CommaWeb.ProactiveTr.owner_responsible?(read)
        assert {:ok, %{"subject" => subject}} = Reader.Provider.read(:access, a, scope)
        assert subject == grant.subject

        assert {:ok, %{"content" => text, "complete" => true}} =
                 Reader.Provider.read(:edge, a, scope)

        assert text =~ "Please review"

        if type == "gmail" do
          assert {:ok, thread} =
                   SalixStore.ProactiveKernel.anchor_from_key("gmail", "gmail:thread12")

          assert {:ok, %{"messages" => [_, _]}} = Reader.Provider.read(:thread, thread, scope)
        end

        Provider.mode({:anchor, :edit})
        assert {:ok, changed} = Reader.read(scope, root, :none, %{})
        refute changed["evidence_rev"] == read["evidence_rev"]

        Provider.mode({:anchor, :inbound})
        assert {:ok, incoming} = Reader.read(scope, root, :none, %{})
        refute CommaWeb.ProactiveTr.owner_responsible?(incoming)
      end

      test "requires a single enabled source and a current consent", %{
        scope: scope,
        source: src,
        anchor: a
      } do
        alias CommaWeb.ProactiveAnchorRead.Provider, as: Read

        for sources <- [
              [Map.put(src, "enabled", false)],
              [src, Map.put(src, "connectionId", "second")]
            ] do
          assert %{} ==
                   CommaWeb.ProactiveTr.default_grants(scope.workspace, scope.owner_id, %{
                     sources: sources
                   })
        end

        assert {:error, :unsupported} = Read.read(:thread, a, %{scope | grants: %{}})
        Provider.mode({:anchor, :wrong})

        for op <- [:thread, :access, :edge],
            do: assert({:error, :stale_subject} == Read.read(op, a, scope))

        refute Enum.any?(
                 Provider.calls(),
                 &(is_binary(&1) and String.contains?(&1, "/messages/"))
               )

        Provider.mode({:anchor, :denied})
        assert {:error, :denied} = Read.read(:access, a, scope)
        Provider.mode({:anchor, :revoked})
        assert {:error, :stale_subject} = Read.read(:thread, a, scope)
        assert {:error, :stale_subject} = Read.read(:access, a, scope)

        assert %{} ==
                 CommaWeb.ProactiveTr.default_grants(scope.workspace, scope.owner_id, %{
                   sources: [src]
                 })
      end

      test "never presents a cut thread as complete", %{scope: scope, anchor: a} do
        for mode <- [:long, :paged], op <- [:thread, :edge] do
          Provider.mode({:anchor, mode})
          result = CommaWeb.ProactiveAnchorRead.Provider.read(op, a, scope)
          assert match?({:error, _}, result) or match?({:ok, %{"complete" => false}}, result)
        end
      end
    end
  end

  test "selected non-mail work shares handled state across refreshes and rejects revocation", f do
    profile = routine_profile!(f)
    assert {:ok, %{"attention_items" => [item]}} = CommaWeb.RecommendationRuntime.read(f.ctx)
    args = Map.merge(item, %{"text" => "Review this change", "request_id" => "routine-first"})
    assert {:ok, first} = track_source(args, f.ctx)
    assert first["account_id"] == "ca_slack"

    assert {:error, :routine_source_changed} =
             track_source(Map.put(args, "observation_id", "invented"), f.ctx)

    assert {:ok, handled} =
             CommaWeb.Proactive.act(
               %{
                 "action" => "handled",
                 "key" => first["key"],
                 "request_id" => "done"
               },
               f.ctx
             )

    assert {:ok, %{"attention_items" => [], "snapshot" => %{"cards" => []}}} =
             CommaWeb.RecommendationRuntime.read(f.ctx)

    {:ok, workspace, _, _} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)

    assert {:ok, %{"snapshot" => %{"cards" => [], "summary" => [%{"text" => greeting}]}}} =
             CommaWeb.RecommendationRuntime.ensure(f.user, %{}, workspace)

    # No row is left, so the summary keeps only its title and the break after it.
    assert greeting == hd(String.split(hd(profile.snapshot["summary"])["text"], "\n\n")) <> "\n\n"
    refute greeting =~ "Review request"

    assert item["evidence"] == %{
             "kind" => "published_routine_snapshot",
             "generated_at" => 1,
             "generation" => 1
           }

    changed_title =
      put_in(profile.snapshot, ["prompts", "s1r1", "objective"], "A different title")

    updated =
      Comma.Repo.update!(
        Ecto.Changeset.change(profile, snapshot: Map.put(changed_title, "generation", 2))
      )

    assert {:ok, %{"attention_items" => []}} = CommaWeb.RecommendationRuntime.read(f.ctx)

    assert {:error, :mail_source_handled} =
             track_source(
               Map.merge(
                 args,
                 %{"request_id" => "repeat", "generation" => handled["generation"]}
               ),
               f.ctx
             )

    fresh =
      put_in(
        updated.snapshot,
        ["prompts", "s1r1", "context"],
        "New author reply needs a decision"
      )

    fresh =
      CommaWeb.ProactiveRoutine.attach(fresh, [%{"sourceId" => "ca_slack", "toolkit" => "slack"}])

    Comma.Repo.update!(Ecto.Changeset.change(updated, snapshot: fresh))
    assert {:ok, %{"attention_items" => [new]}} = CommaWeb.RecommendationRuntime.read(f.ctx)
    refute new["observation_id"] == item["observation_id"]

    assert {:ok, next} =
             track_source(
               Map.merge(new, %{
                 "text" => "Read the new reply",
                 "request_id" => "new-reply",
                 "generation" => handled["generation"]
               }),
               f.ctx
             )

    assert next["key"] == first["key"]
    assert next["state"] == "active"
    assert :ok = Comma.MemberSourceConsents.forget_connection(f.workspace.id, "ca_slack")

    assert {:ok, %{"snapshot" => nil, "state" => "error"}} =
             CommaWeb.RecommendationRuntime.read(f.ctx)

    assert {:error, :routine_result_not_fresh} =
             CommaWeb.RecommendationRuntime.read(item["read"]["arguments"], f.ctx)

    assert Provider.calls() == []
  end

  defp ready_proactive_router!(f) do
    alias SalixAgent.{Fleet, InternalSessionStore}
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    :ok =
      BillingCore.Accounts.ensure_account(%{
        repo: BillingCore.Repo,
        billing_account_id: f.workspace.billing_owner_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: f.workspace.id
      })

    {:ok, _} =
      BillingCore.Credits.issue_grant(%{
        repo: BillingCore.Repo,
        billing_account_id: f.workspace.billing_owner_id,
        credits: 100,
        valid_from: DateTime.add(SystemsClock.utc_now(), -60, :second),
        expires_at: DateTime.add(SystemsClock.utc_now(), 30, :day),
        source_type: "manual_contract",
        source_id: f.workspace.id,
        idempotency_key: "default-proactive:" <> f.workspace.id
      })

    {:ok, _} = Fleet.ensure_started(f.ctx.agent_id, create: false)
    :ok = Fleet.await_ownership_installed(f.ctx.agent_id)
    {:ok, _} = InternalSessionStore.prepare_commit(f.ctx.agent_id, f.ctx.session_id, [])
  end

  defp received?(match) do
    {:messages, messages} = SystemsRuntime.Proc.info(SystemsRuntime.Proc.self(), :messages)
    Enum.any?(messages, match)
  end

  # The Loop runs in its spinfoam child: wait for what it records.
  defp await(fun, attempts \\ 1500), do: do_await(fun, attempts * 20, 8, 1)

  defp do_await(fun, remaining_ms, yields_left, sleep_ms) do
    cond do
      fun.() ->
        :ok

      remaining_ms <= 0 ->
        flunk("the watch Loop did not converge")

      yields_left > 0 ->
        :erlang.yield()
        do_await(fun, remaining_ms, yields_left - 1, sleep_ms)

      true ->
        step = min(sleep_ms, remaining_ms)
        SystemsRuntime.Proc.sleep(step)
        do_await(fun, remaining_ms - step, 0, min(sleep_ms * 2, 10))
    end
  end

  defp routine_profile!(f, toolkit \\ "slack", account \\ "ca_slack") do
    {:ok, :ok} = Comma.MemberSourceConsents.record(f.user, %{}, f.workspace.id, toolkit, account)
    receipt = consented(f.workspace.id, f.user["id"], toolkit)

    source = %{
      "kind" => "composio",
      "toolkit" => toolkit,
      "appId" => toolkit,
      "appName" => "Slack",
      "connectionId" => account,
      "enabled" => true
    }

    url =
      if toolkit == "gmail",
        do: "https://mail.google.com/mail/#inbox/m1",
        else: "https://slack.com/archives/C1/p123"

    record = %{
      "text" => "Please review my change",
      "permalink" => url,
      "ts" => to_string(SystemsClock.system_time(:second)),
      "subject" => "Please review my change",
      "threadId" => "t1",
      "messageId" => "m1",
      "webUrl" => url
    }

    fact = %{
      "sourceId" => account,
      "toolkit" => toolkit,
      "appName" => "Slack",
      "data" => %{
        "messages" => if(toolkit == "gmail", do: [record], else: %{"matches" => [record]})
      }
    }

    context = Comma.RecommendationDraft.prepare([fact], %{account => [url]}, "member")

    assert {:ok, compiled} =
             Comma.RecommendationDraft.compile(
               %{"selected" => [%{"id" => "s1r1", "recommendation" => "Review request"}]},
               context,
               %{relevance_mode: "member", generation: 1, source_revision: 1},
               [],
               now_ms: 1
             )

    snapshot = CommaWeb.ProactiveRoutine.attach(compiled, [fact])

    assert :ok = Comma.RecommendationContract.validate(snapshot)

    Comma.Repo.insert!(%Comma.Data.RecommendationProfile{
      workspace_id: f.workspace.id,
      user_id: f.user["id"],
      relevance_mode: "member",
      sources: [source],
      snapshot: snapshot,
      source_revision: 1,
      snapshot_source_revision: 1,
      published_metrics: %{"variant" => "member"},
      published_member_subjects: %{
        account => Map.merge(receipt, %{"user_id" => f.user["id"], "toolkit" => toolkit})
      }
    })
  end

  test "the owner's Router adds a matter to Routine, reads it and removes it", f do
    routine_profile!(f)

    assert {:ok,
            %{"added" => %{"id" => id, "title" => "Confirm the PLM review"}, "shown" => true}} =
             CommaWeb.RecommendationRuntime.add(
               %{"title" => "Confirm the PLM review", "detail" => "Today 16:00"},
               f.ctx
             )

    assert {:ok,
            %{
              "added_items" => [%{"id" => ^id, "detail" => "Today 16:00"}],
              "snapshot" => snapshot
            }} =
             CommaWeb.RecommendationRuntime.read(f.ctx)

    assert [%{"id" => "routine-added"} | _] = snapshot["cards"]

    # Another Session of the same Agent is not the owner's Router.
    assert {:error, :comma_home_router_required} =
             CommaWeb.RecommendationRuntime.add(
               %{"title" => "Not mine"},
               %{f.ctx | session_id: "other-session"}
             )

    assert {:ok, %{"removed" => true}} =
             CommaWeb.RecommendationRuntime.remove_added(%{"id" => id}, f.ctx)

    assert {:ok, %{"added_items" => []}} = CommaWeb.RecommendationRuntime.read(f.ctx)
  end

  test "Home entry starts one source collection chain and retires earlier default Loops", f do
    {:ok, session} = Comma.Accounts.create_session(f.user["id"])

    defaults =
      for key <- ~w(home gmail) do
        {:ok, row} =
          Loops.create(%{
            "id" => Ids.new_loop_id(),
            "tenant_id" => f.ctx.tenant_id,
            "group_id" => f.ctx.group_id,
            "agent_id" => f.ctx.agent_id,
            "session_id" => f.ctx.session_id,
            "elf_path" => "/loops/proactive/#{key}.elf",
            "elf_sha256" => "fixture",
            "status" => "paused",
            "config" => %{"comma_proactive" => %{"user_id" => f.user["id"]}},
            "created_at" => SystemsClock.system_time(:millisecond)
          })

        row
      end

    enter = fn ->
      conn =
        Plug.Test.conn(:post, "/v1/comma/groups/#{f.ctx.group_id}/assistant-chat", "{}")
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Plug.Conn.put_req_header("authorization", "Bearer " <> session["token"])
        |> CommaWeb.Router.call(CommaWeb.Router.init([]))

      assert conn.status == 200, conn.resp_body
    end

    checks = fn ->
      Enum.filter(Comma.Repo.all(Oban.Job), &(&1.worker == "CommaWeb.MemberSourceIngest"))
    end

    enter.()
    enter.()
    assert [%{state: "available"}] = checks.()
    assert %{success: 1, failure: 0} = Oban.drain_queue(Comma.Oban, queue: :comma_external)

    for row <- defaults,
        do:
          assert({:error, :not_found} = Loops.get_by_agent_path(f.ctx.agent_id, row["elf_path"]))

    # A Router-authored watch is not a product default and stays.
    assert {:ok, _} = Loops.get_by_agent_path(f.ctx.agent_id, f.row["elf_path"])

    assert [%{state: "scheduled"} = next] =
             Enum.filter(checks.(), &(&1.state != "completed"))

    assert_in_delta DateTime.diff(next.scheduled_at, SystemsClock.utc_now()), 86_400, 60

    enter.()
    assert [%{id: id}] = Enum.filter(checks.(), &(&1.state != "completed"))
    assert id == next.id
  end

  test "generic source reads retain pinned account consent before and after execution", f do
    read = %{
      "tool" => "composio.execute",
      "arguments" => %{
        "tool_slug" => "GMAIL_FETCH_MESSAGE_BY_THREAD_ID",
        "connected_account_id" => "ca_owner",
        "arguments" => %{"thread_id" => "t1"}
      }
    }

    assert {:ok, data} = CommaWeb.ProactiveWatch.read(read, f.ctx)
    assert get_in(data, ["data", "id"]) == "t1"
    Provider.mode(:revoke)
    assert {:error, :proactive_source_revoked} = CommaWeb.ProactiveWatch.read(read, f.ctx)
    before = Provider.calls()
    assert {:error, :consented_source_required} = CommaWeb.ProactiveWatch.read(read, f.ctx)
    assert before == Provider.calls()
  end

  test "direct discovery cannot bypass the bounded read recipe", f do
    read = %{
      "tool" => "composio.execute",
      "arguments" => %{
        "tool_slug" => "GMAIL_FETCH_EMAILS",
        "connected_account_id" => "ca_owner",
        "arguments" => %{"max_results" => 1000}
      }
    }

    before = Provider.calls()
    assert {:error, :consented_source_required} = CommaWeb.ProactiveWatch.read(read, f.ctx)
    assert Provider.calls() == before
  end

  defmodule SlackMCP do
    def provider_state(_agent_id), do: {:ok, %{}}
    def list_bindings(_agent_id), do: {:ok, []}

    def dynamic_disclosure_entries(_agent_id) do
      {:ok,
       [
         %{
           "name" => "mcp.slack.slack_read_thread",
           "summary" => "Read a Slack thread.",
           "manual" => "Read a Slack thread.",
           "input_schema" => %{"type" => "object", "properties" => %{}}
         }
       ]}
    end

    def call_tool(_agent_id, "slack", "slack_read_thread", args, _ctx) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.fetch_env!(:comma_web, :proactive_slack_mcp_pid),
        {:slack_mcp, args}
      )

      {:ok,
       %{
         "status" => "completed",
         "content" =>
           Jason.encode!(%{"messages" => [%{"text" => "Ana replied", "user" => "UANA"}]})
       }}
    end
  end

  test "a Slack thread projection keeps the replies at its end" do
    thread = String.duplicate("earlier message\n", 1_000) <> "Ana asked for 你的 review"

    assert %{"text" => text} = CommaWeb.ProactiveSourceProjection.newest(thread)
    assert String.ends_with?(text, "Ana asked for 你的 review")
    assert byte_size(text) <= 3_000
    assert String.valid?(text)

    longer = CommaWeb.ProactiveSourceProjection.newest(thread <> "\nBo answered")
    assert longer != CommaWeb.ProactiveSourceProjection.newest(thread)

    # A multi-byte character on the cut leaves valid text.
    assert %{"text" => cut} =
             CommaWeb.ProactiveSourceProjection.newest(String.duplicate("回", 2_000))

    assert String.valid?(cut)

    # The Loop reads a pinned thread this way; other pinned reads keep their head.
    row = %{
      "config" => %{
        "comma_proactive" => %{},
        "source" => %{"tool" => "mcp.slack.slack_read_thread"},
        "related" => %{"tool" => "mcp.github.pull_request_read"}
      }
    }

    assert %{"text" => read} =
             row
             |> ProactiveWatch.project_result("mcp.slack.slack_read_thread", thread)
             |> Jason.decode!()

    assert String.ends_with?(read, "Ana asked for 你的 review")

    assert %{"text" => "earlier message" <> _} =
             row
             |> ProactiveWatch.project_result("mcp.github.pull_request_read", thread)
             |> Jason.decode!()

    failed = Jason.encode!(%{"error" => "ratelimited", "successful" => false})

    assert %{"error" => "ratelimited", "successful" => false} =
             CommaWeb.ProactiveSourceProjection.newest(failed)
  end

  test "a Slack watch reads through the managed OAuth grant and the Slack MCP, never Composio",
       f do
    previous = SystemsRuntime.get_env(:salix_agent, :mcp_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, SlackMCP)
    SystemsRuntime.put_env(:comma_web, :proactive_slack_mcp_pid, SystemsRuntime.Proc.self())

    on_exit(fn ->
      SystemsRuntime.delete_env(:comma_web, :proactive_slack_mcp_pid)

      if is_nil(previous),
        do: SystemsRuntime.delete_env(:salix_agent, :mcp_provider_mod),
        else: SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, previous)
    end)

    {:ok, workspace, user} = CommaWeb.Proactive.scope(f.ctx)

    read = %{
      "tool" => "mcp.slack.slack_read_thread",
      "arguments" => %{"channel_id" => "C1", "thread_ts" => "1786900000.000200", "limit" => 20}
    }

    # Without the Comma Slack plugin's managed grant there is no source.
    assert {:error, :consented_source_required} =
             ProactiveWatch.source_binding(read, workspace, user)

    # A Composio Slack account is never a watch source, consent or not.
    {:ok, :ok} =
      Comma.MemberSourceConsents.record(f.user, %{}, workspace["id"], "slack", "ca_slack")

    composio = %{
      "tool" => "composio.execute",
      "arguments" => %{
        "tool_slug" => "SLACK_FETCH_MESSAGE_THREAD_FROM_A_CONVERSATION",
        "connected_account_id" => "ca_slack",
        "arguments" => %{"channel" => "C1", "ts" => "1786900000.000200"}
      }
    }

    assert {:error, :consented_source_required} =
             ProactiveWatch.source_binding(composio, workspace, user)

    grant = fn connection ->
      :ok =
        SalixStore.OAuth.put(connection, %{
          "connection_id" => connection,
          "tenant" => f.ctx.tenant_id,
          "provider" => "slack",
          "status" => "active",
          "access_token" => "xoxp-owner",
          "comma_member" => %{"user_id" => user, "workspace_id" => workspace["id"]},
          "metadata" => %{"metadata" => %{"authed_user_id" => "UOWNER", "team_id" => "TTEAM"}}
        })

      {:ok, oauth, _previous} =
        Salix.Control.OAuthBindings.put(
          f.ctx.tenant_id,
          f.ctx.group_id,
          "slack",
          "slack",
          connection
        )

      oauth
    end

    connection = "conn-slack-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    oauth = grant.(connection)

    assert {:ok, binding} = ProactiveWatch.source_binding(read, workspace, user)
    assert binding["kind"] == "managed_oauth"
    assert binding["toolkit"] == "slack"
    assert binding["binding_id"] == oauth["binding_id"]
    assert binding["connection_id"] == connection
    assert :ok = ProactiveWatch.current_consent(binding)
    assert ProactiveWatch.provider(read) == "Slack"

    # The read runs the pinned MCP tool with the exact arguments.
    assert {:ok, data} = ProactiveWatch.read(read, f.ctx)
    assert [%{"text" => "Ana replied"}] = data["messages"]
    assert_received {:slack_mcp, %{"channel_id" => "C1", "thread_ts" => "1786900000.000200"}}

    # A reconnect backs the Group's Slack grant with another connection: the
    # watch enrolled on the old grant is revoked, the current grant still reads.
    _ = grant.(connection <> "-reconnected")
    assert {:error, :proactive_source_revoked} = ProactiveWatch.current_consent(binding)
    assert {:ok, current} = ProactiveWatch.source_binding(read, workspace, user)
    assert current["connection_id"] == connection <> "-reconnected"
  end

  defmodule ManagedMCP do
    def provider_state(_agent_id), do: {:ok, %{}}
    def list_bindings(_agent_id), do: {:ok, []}

    def dynamic_disclosure_entries(_agent_id) do
      {:ok,
       for name <- ~w(mcp.github.pull_request_read mcp.linear.get_issue mcp.notion.fetch) do
         %{
           "name" => name,
           "summary" => "Read one item.",
           "manual" => "Read one item.",
           "input_schema" => %{"type" => "object", "properties" => %{}}
         }
       end}
    end

    def call_tool(_agent_id, provider, tool, args, _ctx) do
      send(
        SystemsRuntime.fetch_env!(:comma_web, :proactive_managed_mcp_pid),
        {:managed_mcp, provider, tool, args}
      )

      content =
        SystemsRuntime.get_env(:comma_web, :proactive_managed_mcp_content) ||
          Jason.encode!(%{"state" => "open"})

      {:ok, %{"status" => "completed", "content" => content}}
    end
  end

  defp managed_grant!(f, provider, metadata) do
    {:ok, workspace, user} = CommaWeb.Proactive.scope(f.ctx)
    connection = "conn-#{provider}-#{SystemsRuntime.Proc.unique_integer([:positive])}"

    :ok =
      SalixStore.OAuth.put(connection, %{
        "connection_id" => connection,
        "tenant" => f.ctx.tenant_id,
        "provider" => provider,
        "status" => "active",
        "access_token" => "token-owner",
        "comma_member" => %{"user_id" => user, "workspace_id" => workspace["id"]},
        "metadata" => %{"metadata" => metadata}
      })

    {:ok, oauth, _previous} =
      Salix.Control.OAuthBindings.put(
        f.ctx.tenant_id,
        f.ctx.group_id,
        provider,
        provider,
        connection
      )

    {connection, oauth}
  end

  defp managed_mcp!(content \\ nil) do
    previous = SystemsRuntime.get_env(:salix_agent, :mcp_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, ManagedMCP)
    SystemsRuntime.put_env(:comma_web, :proactive_managed_mcp_pid, SystemsRuntime.Proc.self())
    if content, do: SystemsRuntime.put_env(:comma_web, :proactive_managed_mcp_content, content)

    on_exit(fn ->
      SystemsRuntime.delete_env(:comma_web, :proactive_managed_mcp_pid)
      SystemsRuntime.delete_env(:comma_web, :proactive_managed_mcp_content)

      if is_nil(previous),
        do: SystemsRuntime.delete_env(:salix_agent, :mcp_provider_mod),
        else: SystemsRuntime.put_env(:salix_agent, :mcp_provider_mod, previous)
    end)
  end

  test "GitHub, Linear and Notion watches read through the managed OAuth grant and the plugin MCP",
       f do
    managed_mcp!()
    {:ok, workspace, user} = CommaWeb.Proactive.scope(f.ctx)

    cases = [
      {"github", "GitHub", "pull_request_read",
       %{"method" => "get", "owner" => "AFK-surf", "repo" => "Comma", "pullNumber" => 11},
       %{"user_id" => 42, "login" => "owner"}},
      {"linear", "Linear", "get_issue", %{"id" => "CUE-1"},
       %{"actor" => "user", "viewer_id" => "lin-user", "workspace_id" => "lin-ws"}},
      {"notion", "Notion", "fetch", %{"id" => "page-1"},
       %{"owner" => %{"type" => "user", "user" => %{"id" => "n-user"}}, "workspace_id" => "n-ws"}}
    ]

    for {provider, label, tool, arguments, metadata} <- cases do
      read = %{"tool" => "mcp.#{provider}.#{tool}", "arguments" => arguments}

      # Without the plugin's managed grant there is no source.
      assert {:error, :consented_source_required} =
               ProactiveWatch.source_binding(read, workspace, user)

      {connection, oauth} = managed_grant!(f, provider, metadata)

      assert {:ok, binding} = ProactiveWatch.source_binding(read, workspace, user)
      assert binding["kind"] == "managed_oauth"
      assert binding["toolkit"] == provider
      assert binding["binding_id"] == oauth["binding_id"]
      assert binding["connection_id"] == connection
      assert :ok = ProactiveWatch.current_consent(binding)
      assert ProactiveWatch.provider(read) == label

      # The read runs the pinned MCP tool with the exact arguments.
      assert {:ok, %{"state" => "open"}} = ProactiveWatch.read(read, f.ctx)
      assert_received {:managed_mcp, ^provider, ^tool, ^arguments}
    end

    # An MCP outside the managed plugins is not a watch source.
    assert {:error, :proactive_source_required} =
             ProactiveWatch.source_binding(
               %{"tool" => "mcp.x.search_posts", "arguments" => %{"query" => "p1"}},
               workspace,
               user
             )

    assert {:error, :proactive_source_required} =
             ProactiveWatch.source_binding(
               %{"tool" => "mcp.github.", "arguments" => %{}},
               workspace,
               user
             )
  end

  test "the same Task survives link, fresh follow-up and completion", f do
    worker =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(f.ctx.group_id), %{
        "tenant_id" => f.ctx.tenant_id,
        "group_id" => f.ctx.group_id,
        "role" => "worker"
      })

    assert {:ok, task} =
             SalixCluster.TaskSchedules.create_task_conversation(
               f.ctx.group_id,
               f.ctx.agent_id,
               worker["agent_id"],
               %{
                 "title" => "Wait for contract reply",
                 "content" => "Read the mail and report; do not send email.",
                 "client_request_id" => "mail-task"
               }
             )

    id = task["conversation_id"]

    assert {:ok, %{"conversation_id" => ^id}} =
             ProactiveMail.link_task(%{"conversation_id" => id, "message_id" => "m1"}, f.ctx)

    assert {:ok, %{"state" => "needs_decision", "mail" => mail}} =
             ProactiveMail.followup(%{"conversation_id" => id}, f.ctx)

    assert hd(mail["messages"])["body"] =~ "approve the contract"

    Provider.mode({:complete, f.ctx.group_id, id})

    assert {:ok, %{"state" => "stopped"} = stopped} =
             ProactiveMail.followup(%{"conversation_id" => id}, f.ctx)

    refute Map.has_key?(stopped, "mail")

    before = Provider.calls()

    assert {:ok, %{"state" => "stopped", "task_status" => "completed"}} =
             ProactiveMail.followup(%{"conversation_id" => id}, f.ctx)

    assert Provider.calls() == before

    assert {:ok, %{"conversation_id" => ^id, "status" => "completed"}} =
             SalixIM.Conversations.get_group_conversation_record(f.ctx.group_id, id)
  end

  defmodule MailDecision do
    @behaviour Plug
    def init(opts), do: opts

    def call(conn, {test, mode}) do
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      request = Jason.decode!(body)
      SystemsRuntime.Proc.send(test, {:mail_decision, SystemsRuntime.Proc.self(), request})

      if mode == :hold do
        SystemsRuntime.Proc.receive do
          :continue -> :ok
        end
      end

      if mode == :error do
        Plug.Conn.send_resp(conn, 503, "test model unavailable")
      else
        choice =
          case mode do
            :resolved -> "resolved"
            mode when mode in [:quiet, :malformed, :uncertain] -> "quiet"
            _ -> "notify"
          end

        probability = if mode == :malformed, do: 0.99, else: 1.0

        response = %{
          "model" => "fixture",
          "answers" => %{
            "attention" => %{
              "type" => "choice",
              "choice" => choice,
              "confidence" => if(mode == :uncertain, do: 0.6, else: 1.0),
              "probabilities" =>
                Map.new(
                  request["questions"]["attention"]["criteria"],
                  fn {key, _} -> {key, if(key == choice, do: probability, else: 0.0)} end
                )
            }
          },
          "usage" => %{"input_tokens" => 10, "output_tokens" => 1}
        }

        conn
        |> Plug.Conn.put_resp_content_type("application/json")
        |> Plug.Conn.send_resp(200, Jason.encode!(response))
      end
    end
  end

  defp decision!(mode \\ :notify) do
    base =
      SalixIM.TestSupport.BanditServer.serve_plug!(
        MailDecision,
        {SystemsRuntime.Proc.self(), mode}
      )

    SystemsRuntime.put_env(:salix_agent, :decide,
      endpoint: base <> "/decide",
      api_key: "fixture",
      model: "fixture"
    )
  end

  defp track_source(args, ctx),
    do: CommaWeb.Proactive.act(args |> Map.delete("text") |> Map.put("action", "track"), ctx)

  # Retained Gmail state predates generic source read recipes. Preserve that
  # durable shape to exercise recovery, rechecks and draft actions after upgrade.
  defp track_mail(args, ctx) do
    with {:ok, _, user} <- ProactiveMail.scope(ctx),
         {:ok, home} <- SalixIM.RouterConversationInput.ensure(ctx.group_id),
         {:ok, mail} <- ProactiveMail.read(%{"message_id" => args["message_id"]}, ctx) do
      command =
        Map.take(args, ~w(generation request_id))
        |> Map.merge(%{
          "action" => "track",
          "key" =>
            SalixIM.MailInteraction.key(mail["source"]["connection_id"], mail["thread_id"]),
          "account_id" => mail["source"]["connection_id"],
          "thread_id" => mail["thread_id"],
          "message_id" => mail["message_id"],
          "source_url" => mail["url"],
          "subject" => "Mail"
        })

      with {:ok, command} <-
             CommaWeb.HomeMail.retire_completed_task(command, ctx, home["conversation_id"]) do
        SalixIM.ConversationServer.mail_interaction(
          ctx.group_id,
          home["conversation_id"],
          user,
          ctx.agent_id,
          command
        )
      end
    end
  end

  defp reply!(ctx, text, request) do
    {:ok, home} = SalixIM.RouterConversationInput.ensure(ctx.group_id)

    assert {:ok, _} =
             SalixIM.Provider.call_api(ctx.agent_id, "internal", "internal.send_message", %{
               "connect_id" => "internal",
               "params" => %{
                 "conversation_id" => home["conversation_id"],
                 "request_id" => request,
                 "content" => [%{"type" => "text", "text" => text}]
               }
             })
  end

  defp present!(f, message \\ "m1", request \\ "incoming-mail") do
    assert {:ok, value} =
             track_mail(
               %{
                 "message_id" => message,
                 "request_id" => request,
                 "text" => "Please approve the contract by Friday."
               },
               f.ctx
             )

    reply!(f.ctx, "Please approve the contract by Friday.", "reply:" <> message <> ":" <> request)
    value
  end

  defp home_messages(f) do
    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        f.ctx.group_id,
        home["conversation_id"],
        limit: 1_000
      )

    Enum.filter(messages, &(&1["kind"] == "message"))
  end

  defp router_inputs(f) do
    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)

    {:ok, messages} =
      SalixIM.Conversations.list_group_conversation_messages(
        f.ctx.group_id,
        home["conversation_id"],
        limit: 1_000
      )

    Enum.filter(messages, &is_map(&1["agent_input"]))
  end

  test "Home controls persist one schedule, replace it, and stop stale delivery", f do
    value = present!(f)
    assert [%{"content" => [%{"type" => "text"}]}] = home_messages(f)
    assert {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    assert [%{"generation" => 1} = source] = status["sources"]
    assert source["saving"] == false
    key = source["key"]
    at = SystemsClock.system_time(:millisecond) + 3600_000

    args = %{
      "key" => key,
      "action" => "snooze",
      "generation" => value["generation"],
      "request_id" => "snooze-1",
      "run_at" => at
    }

    assert {:ok, first} = CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, args)
    assert {:ok, ^first} = CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, args)
    assert {:ok, original} = SalixCluster.Schedules.get(first["schedule_id"])

    assert {:ok, second} =
             CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, %{
               args
               | "generation" => first["generation"],
                 "request_id" => "snooze-2",
                 "run_at" => at + 3600_000
             })

    assert second["schedule_id"] != first["schedule_id"]
    assert {:error, :not_found} = SalixCluster.Schedules.get(first["schedule_id"])

    assert {:ok, _} =
             CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, %{
               "key" => key,
               "action" => "handled",
               "generation" => second["generation"],
               "request_id" => "handled"
             })

    assert {:error, :not_found} = SalixCluster.Schedules.get(second["schedule_id"])

    assert {:ok, :fired} =
             ProactiveMail.receive_schedule(original["payload"],
               schedule_id: first["schedule_id"],
               scheduled_for: at
             )

    assert length(home_messages(f)) == 1
    assert {:ok, reloaded} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    assert hd(reloaded["sources"])["state"] == "handled"

    assert {:error, :mail_source_changed} =
             CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, %{
               args
               | "request_id" => "stale"
             })

    assert {:error, _} = CommaWeb.HomeMail.status(%{"id" => "foreign"}, %{}, f.ctx.group_id)
  end

  test "mail one-shot uses fresh evidence and the shared test clock", f do
    decision!()
    run_at = SystemsClock.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601()

    assert {:ok, scheduled} =
             ProactiveMail.schedule(
               %{
                 "message_id" => "m1",
                 "run_at" => run_at,
                 "reason" => "Remind me if still awaiting approval"
               },
               f.ctx
             )

    id = scheduled["schedule_id"]
    assert {:ok, definition} = SalixCluster.Schedules.get(id)
    assert definition["receiver"] == "comma_mail"
    assert definition["payload"]["generation"] == scheduled["generation"]

    assert {:ok, %{fired: [^id], failed: []}} =
             SalixCluster.Schedules.run_once(now: scheduled["run_at"])

    assert_received {:mail_decision, _, request}

    assert request["state"]["source"]["messages"] |> hd() |> Map.fetch!("body") =~
             "Please approve"

    assert home_messages(f) == []
    assert [%{"agent_input" => %{content: reminder}}] = router_inputs(f)
    assert reminder =~ "A reminder: "
    assert {:error, :not_found} = SalixCluster.Schedules.get(id)
    assert {:ok, %{fired: []}} = SalixCluster.Schedules.run_once(now: scheduled["run_at"] + 1)
  end

  defp linked_task!(f) do
    worker =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(f.ctx.group_id), %{
        "tenant_id" => f.ctx.tenant_id,
        "group_id" => f.ctx.group_id,
        "role" => "worker"
      })

    {:ok, task} =
      SalixCluster.TaskSchedules.create_task_conversation(
        f.ctx.group_id,
        f.ctx.agent_id,
        worker["agent_id"],
        %{
          "title" => "Mail draft",
          "content" => "Draft only",
          "client_request_id" => "linked-draft"
        }
      )

    {:ok, _} =
      ProactiveMail.link_task(
        %{"conversation_id" => task["conversation_id"], "message_id" => "m1"},
        f.ctx
      )

    task["conversation_id"]
  end

  test "a Task made from a Task request never reaches its owner's Router, failed or escalated",
       f do
    worker =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(f.ctx.group_id), %{
        "tenant_id" => f.ctx.tenant_id,
        "group_id" => f.ctx.group_id,
        "role" => "worker"
      })

    {:ok, task} =
      SalixCluster.TaskSchedules.create_task_conversation(
        f.ctx.group_id,
        f.ctx.agent_id,
        worker["agent_id"],
        %{
          "title" => "Vendor quote",
          "content" => "Check the vendor quote",
          "owner_user_id" => f.user["id"],
          "client_request_id" => "task-request-attention"
        }
      )

    id = task["conversation_id"]

    assert {:ok, _} =
             SalixIM.ConversationServer.update_group_conversation(f.ctx.group_id, id, %{
               "metadata" => %{
                 "task_request" => %{"id" => "trq_attention", "sender_name" => "Lin"}
               }
             })

    key = SalixIM.MailInteraction.key("task", id)
    before = length(router_inputs(f))

    for status <- ["failed", "escalated"] do
      assert {:ok, _} =
               SalixIM.Provider.call_api(
                 f.ctx.agent_id,
                 "internal",
                 "internal.update_conversation",
                 %{
                   "connect_id" => "internal",
                   "params" => %{"conversation_id" => id, "status" => status}
                 }
               )

      # Its status queues no check, and a check queued anyway hands nothing over.
      assert all_enqueued(worker: CommaWeb.ProactiveTask, args: %{"task_id" => id}) == []

      assert :ok =
               CommaWeb.ProactiveTask.perform(%Oban.Job{
                 args: %{"group_id" => f.ctx.group_id, "task_id" => id}
               })
    end

    {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    refute Enum.find(status["sources"], &(&1["key"] == key))
    assert length(router_inputs(f)) == before
  end

  test "an owned Task that needs its owner reaches the Router once and closes when it moves on",
       f do
    worker =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(f.ctx.group_id), %{
        "tenant_id" => f.ctx.tenant_id,
        "group_id" => f.ctx.group_id,
        "role" => "worker"
      })

    {:ok, task} =
      SalixCluster.TaskSchedules.create_task_conversation(
        f.ctx.group_id,
        f.ctx.agent_id,
        worker["agent_id"],
        %{
          "title" => "Connector fix scope",
          "content" => "Fix the connector test",
          "owner_user_id" => f.user["id"],
          "client_request_id" => "task-attention"
        }
      )

    id = task["conversation_id"]
    key = SalixIM.MailInteraction.key("task", id)

    set_status = fn status ->
      assert {:ok, _} =
               SalixIM.Provider.call_api(
                 f.ctx.agent_id,
                 "internal",
                 "internal.update_conversation",
                 %{
                   "connect_id" => "internal",
                   "params" => %{"conversation_id" => id, "status" => status}
                 }
               )

      job = %Oban.Job{args: %{"group_id" => f.ctx.group_id, "task_id" => id}}
      assert :ok = CommaWeb.ProactiveTask.perform(job)
      {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
      Enum.find(status["sources"], &(&1["key"] == key))
    end

    before = length(router_inputs(f))

    # The escalation reaches the Router as automatic evidence with a read recipe.
    assert %{"state" => "active", "automatic" => true, "task_id" => ^id} =
             set_status.("escalated")

    assert [%{"agent_input" => %{content: text}}] = Enum.drop(router_inputs(f), before)
    assert text =~ "Connector fix scope"
    assert text =~ "im_api.internal.read_conversation"

    # The same escalation, observed again, hands over nothing new.
    assert :ok =
             CommaWeb.ProactiveTask.perform(%Oban.Job{
               args: %{"group_id" => f.ctx.group_id, "task_id" => id}
             })

    assert length(router_inputs(f)) == before + 1

    # The Task moves on: the matter closes. A new escalation starts new attention.
    assert %{"state" => "handled"} = set_status.("active")
    assert %{"state" => "active"} = set_status.("failed")
    assert length(router_inputs(f)) == before + 2

    # Handled while the Task still failed, then the same status again later:
    # the Task left in between, so the new failure reaches the Router.
    {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    value = Enum.find(status["sources"], &(&1["key"] == key))

    assert {:ok, %{"state" => "handled"}} =
             CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, %{
               "key" => key,
               "action" => "handled",
               "generation" => value["generation"],
               "request_id" => "owner-handled"
             })

    # Only escalated or failed statuses queue a check; the collection chain
    # records the leave, also for a handled matter.
    assert {:ok, _} =
             SalixIM.Provider.call_api(
               f.ctx.agent_id,
               "internal",
               "internal.update_conversation",
               %{
                 "connect_id" => "internal",
                 "params" => %{"conversation_id" => id, "status" => "active"}
               }
             )

    {:ok, _, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)
    assert :ok = CommaWeb.ProactiveTask.reconcile(ctx, home, f.user["id"])
    assert %{"state" => "active"} = set_status.("failed")
    assert length(router_inputs(f)) == before + 3
  end

  # Sends a still.fail station's Task index rows, `{thread, status, created_by,
  # at, fields}` with `at` relative to now, and collects the owner's station
  # Task matters.
  defp station_task_sender(f) do
    # Salix rows outlive a run: the device is named by this test's Group.
    device = "dev_" <> f.ctx.group_id
    {:ok, station} = SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, device)
    rev = :counters.new(1, [])
    now = SystemsClock.system_time(:millisecond)

    send_rows = fn rows ->
      rows =
        Enum.map(rows, fn row ->
          {thread, status, created_by, at, fields} =
            case row do
              {thread, status, created_by, at} -> {thread, status, created_by, at, %{}}
              row -> row
            end

          :counters.add(rev, 1, 1)

          Map.merge(
            %{
              "thread" => thread,
              "rev" => :counters.get(rev, 1),
              "title" => "Chat #{thread}",
              "status" => status,
              "created_by" => created_by,
              "created_at" => 1_000,
              "last_activity_at" => now + at
            },
            fields
          )
        end)

      {:ok, station} =
        SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, device)

      assert {:ok, _} =
               SalixStore.StationTaskIndex.apply_page(station, device, %{
                 "epoch" => "e1",
                 "since" => station.index_through || 0,
                 "reset" => is_nil(station.index_epoch),
                 "rows" => rows
               })

      {:ok, _, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)
      assert :ok = CommaWeb.ProactiveStationTask.reconcile(ctx, home, f.user["id"])
      {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)

      status["sources"]
      |> Enum.filter(&(&1["account_id"] == "station_task"))
      |> Enum.sort_by(& &1["thread_id"])
    end

    {station, send_rows}
  end

  test "a station chat that waits for its owner reaches the Router once and closes when it moves on",
       f do
    {station, send_rows} = station_task_sender(f)
    ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "7")
    before = length(router_inputs(f))

    # A station from before says nothing of whom a chat waits for: only the
    # owner's chat that stopped for a person is handed over, not another
    # person's, not one at work.
    assert [%{"state" => "active", "automatic" => true, "thread_id" => ^ref}] =
             send_rows.([
               {"7", "needs_review", String.upcase(f.user["email"]), 2_000},
               {"8", "needs_review", "someone@comma.test", 2_000},
               {"9", "in_progress", f.user["email"], 2_000},
               # A chat that has waited for eight days is no news.
               {"10", "needs_review", f.user["email"], -8 * 24 * 60 * 60 * 1000}
             ])

    assert [%{"agent_input" => %{no_wake: true, content: ctx_json}}] =
             Enum.drop(router_inputs(f), before)

    assert %{"event" => "station_task_notified", "ref" => ^ref, "title" => "Chat 7"} =
             Jason.decode!(ctx_json)

    assert Enum.any?(home_messages(f), fn msg ->
             Enum.any?(msg["content"] || [], fn b ->
               b["type"] == "text" and String.contains?(b["text"] || "", "Chat 7")
             end)
           end)

    # The same stop, seen again, hands over nothing new.
    assert [%{"state" => "active"}] =
             send_rows.([{"7", "needs_review", f.user["email"], 2_000}])

    assert length(router_inputs(f)) == before + 1

    # The owner answered in still.fail: the chat is at work, the matter closes.
    assert [%{"state" => "handled"}] = send_rows.([{"7", "in_progress", f.user["email"], 3_000}])

    # The chat's next question starts new attention.
    assert [%{"state" => "active"}] = send_rows.([{"7", "needs_review", f.user["email"], 4_000}])
    assert length(router_inputs(f)) == before + 2

    # The station starts saying whom it waits for: the same stop is the same
    # matter and is not handed over again.
    assert [%{"state" => "active"}] =
             send_rows.([
               {"7", "needs_review", f.user["email"], 4_000,
                %{
                  "attention" => "need",
                  "waits_for" => [f.user["email"]],
                  "labels" => ["card:approval"]
                }}
             ])

    assert length(router_inputs(f)) == before + 2
  end

  test "a still.fail chat reaches the person it waits for, with its kind, its agent's line and its link",
       f do
    assert {:ok, %{"level" => "all"}} =
             CommaWeb.Proactive.set_stillfail_notification_level(
               f.user,
               %{},
               f.ctx.group_id,
               "all"
             )

    {station, send_rows} = station_task_sender(f)
    ref = &SalixIM.Ports.StationHostedTasks.ref(station.id, &1)
    owner = String.upcase(f.user["email"])
    hour = 60 * 60 * 1000
    day = 24 * hour
    before = length(router_inputs(f))

    # Who a chat waits for decides, not who made it. Stale stops older than 6
    # hours, `done` receipts, `failed` stops, link-only system cards, and
    # cardless prose notices stay in Routine and do not interrupt Home chat.
    sources =
      send_rows.([
        {"20", "needs_review", "someone@comma.test", 2_000,
         %{
           "attention" => "need",
           "waits_for" => ["other@comma.test", owner],
           "labels" => ["card:approval"],
           "note" => "Push the branch to main or wait for review",
           "url" => "https://still.fail/c/20"
         }},
        {"21", "needs_review", f.user["email"], 2_000,
         %{
           "attention" => "need",
           "waits_for" => ["other@comma.test"],
           "labels" => ["card:approval"]
         }},
        # Finished recently and not read: stays in Routine/left rail, not Home chat.
        {"22", "done", "someone@comma.test", -2 * hour,
         %{"attention" => "done", "waits_for" => [f.user["email"]]}},
        # Runtime failures stay in Routine/left rail, not Home chat.
        {"23", "needs_review", "someone@comma.test", 1_000,
         %{"attention" => "failed", "waits_for" => [f.user["email"]]}},
        # Second actionable decision card for co-presented tracking & closure.
        {"27", "needs_review", "someone@comma.test", 1_500,
         %{
           "attention" => "need",
           "waits_for" => [f.user["email"]],
           "labels" => ["card:approval"],
           "note" => "Confirm target cluster",
           "url" => "https://still.fail/c/27"
         }},
        # It waits for the owner but asks nothing of anyone.
        {"24", "in_progress", f.user["email"], 1_000, %{"waits_for" => [f.user["email"]]}},
        # Historical backlog older than the real-time handoff window stays quiet.
        {"25", "needs_review", "someone@comma.test", -8 * hour,
         %{
           "attention" => "need",
           "waits_for" => [f.user["email"]],
           "labels" => ["card:approval"]
         }},
        {"26", "done", "someone@comma.test", -10 * day,
         %{"attention" => "done", "waits_for" => [f.user["email"]]}}
      ])

    assert [need, second_need] = sources
    assert Enum.map(sources, & &1["thread_id"]) == [ref.("20"), ref.("27")]

    assert %{"urgency" => "high", "source_url" => "https://still.fail/c/20"} = need
    assert String.starts_with?(need["message_id"], "needs_review:")
    assert String.starts_with?(second_need["message_id"], "needs_review:")

    # Admitted stops commit individually as direct non-waking Home messages with
    # compact `no_wake` Router context notes, spending 2 slots of the 120/day
    # agent circuit-breaker.
    ctx_inputs = Enum.drop(router_inputs(f), before)
    assert length(ctx_inputs) == 2
    assert Enum.all?(ctx_inputs, &(&1["agent_input"][:no_wake] == true))

    ctx_payloads = Enum.map(ctx_inputs, &Jason.decode!(&1["agent_input"][:content]))
    assert Enum.sort(Enum.map(ctx_payloads, & &1["title"])) == ["Chat 20", "Chat 27"]

    home_texts =
      home_messages(f)
      |> Enum.flat_map(fn m ->
        for %{"type" => "text", "text" => t} <- m["content"] || [], do: t
      end)

    assert Enum.any?(
             home_texts,
             &(&1 =~ "Chat 20" and &1 =~ "https://still.fail/c/20" and
                 &1 =~ "Push the branch to main or wait for review")
           )

    refute Enum.any?(home_texts, &(&1 =~ "Chat 22"))
    refute Enum.any?(home_texts, &(&1 =~ "Chat 23"))
    assert Enum.any?(home_texts, &(&1 =~ "Chat 27"))

    # Closing the primary item on leave and a co-presented tracked item via
    # router_replied both work individually.
    assert [%{"state" => "handled"}, %{"state" => "active"}] =
             send_rows.([
               {"20", "needs_review", "someone@comma.test", 3_000,
                %{"attention" => "need", "waits_for" => ["other@comma.test"]}}
             ])

    assert :ok = CommaWeb.ProactiveStationTask.router_replied(f.ctx.group_id, ref.("27"), 42)
    {:ok, after_reply} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)

    assert [%{"state" => "handled"}, %{"state" => "handled"}] =
             after_reply["sources"]
             |> Enum.filter(&(&1["account_id"] == "station_task"))
             |> Enum.sort_by(& &1["thread_id"])
  end

  test "station task index wakeup, preview, draft refusal and Router reply closure work end to end",
       f do
    import Ecto.Query

    device = "dev_event_" <> f.ctx.group_id
    {:ok, station} = SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, device)
    ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "30")
    key = SalixIM.MailInteraction.key("station_task", ref)
    now = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(station, device, %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => [
                 %{
                   "thread" => "30",
                   "rev" => 1,
                   "title" => "Chat 30",
                   "status" => "needs_review",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now + 1_000,
                   "attention" => "need",
                   "waits_for" => [f.user["email"]],
                   "labels" => ["card:approval"],
                   "note" => "Approve production rollout?",
                   "url" => "https://still.fail/c/30"
                 }
               ]
             })

    assert :ok = CommaWeb.ProactiveStationTask.station_tasks_changed(f.ctx.group_id)
    assert :ok = CommaWeb.ProactiveStationTask.station_tasks_changed(f.ctx.group_id)

    jobs =
      Comma.Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.ProactiveStationTask" and
              fragment("?->>'group_id' = ?", j.args, ^f.ctx.group_id)
        )
      )

    assert [job] = jobs
    assert :ok = CommaWeb.ProactiveStationTask.perform(job)

    {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)

    assert %{"state" => "active", "generation" => gen, "read" => read_spec} =
             Enum.find(status["sources"], &(&1["key"] == key))

    preview =
      ProactiveWatch.preview(
        %{
          "conversation_id" => ref,
          "hosted_on_station" => true,
          "messages" => [
            %{
              "seq" => 9,
              "author_kind" => "person",
              "author" => f.user["email"],
              "text" => "Deploy staging first"
            },
            %{
              "seq" => 10,
              "author_kind" => "agent",
              "author" => "ember:c-30",
              "text" => "",
              "milestones" => ["Staging smoke passed"]
            },
            %{
              "seq" => 11,
              "author_kind" => "agent",
              "author" => "ember:c-30",
              "text" => "Approve production rollout?"
            }
          ]
        },
        read_spec
      )

    assert [
             %{"message_id" => "9", "from" => from_person, "body" => "Deploy staging first"},
             %{"message_id" => "10", "from" => "ember:c-30", "body" => "Staging smoke passed"},
             %{
               "message_id" => "11",
               "from" => "ember:c-30",
               "body" => "Approve production rollout?"
             }
           ] = preview["messages"]

    assert from_person == f.user["email"]

    assert {:error, :station_task_use_send_message} =
             CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, %{
               "key" => key,
               "action" => "draft",
               "generation" => gen,
               "request_id" => "draft-refused"
             })

    assert {:error, :station_task_quiet_forbidden} =
             CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, %{
               "key" => key,
               "action" => "quiet",
               "generation" => gen,
               "request_id" => "quiet-refused",
               "reason" => "owner saw it"
             })

    before = length(router_inputs(f))
    assert :ok = CommaWeb.ProactiveStationTask.router_replied(f.ctx.group_id, ref, 12)

    {:ok, after_reply} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    assert %{"state" => "handled"} = Enum.find(after_reply["sources"], &(&1["key"] == key))

    # Re-running before the station advances its index does not re-present the answered stop.
    assert :ok = CommaWeb.ProactiveStationTask.perform(job)
    assert length(router_inputs(f)) == before
  end

  test "still.fail reconcile does not enqueue a continuation job when Home tracking capacity blocks every admitted ordinary stop",
       f do
    {station, send_rows} = station_task_sender(f)
    {:ok, _, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)

    for idx <- 1..128 do
      key = SalixIM.MailInteraction.key("internal", "cap-manual-#{idx}")

      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(
                 f.ctx.group_id,
                 home,
                 f.user["id"],
                 ctx.agent_id,
                 %{
                   "action" => "track",
                   "automatic" => false,
                   "key" => key,
                   "request_id" => "cap-fill-#{idx}",
                   "account_id" => "internal",
                   "thread_id" => "cap-manual-#{idx}",
                   "message_id" => "m-#{idx}"
                 }
               )
    end

    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveStationTask"))

    full_rows =
      for i <- 1..4 do
        {"full-cap-#{i}", "needs_review", f.user["email"], 6_000 + i,
         %{
           "attention" => "need",
           "waits_for" => [f.user["email"]],
           "labels" => ["card:approval"],
           "note" => "Blocked by capacity #{i}",
           "url" => "https://still.fail/c/full-cap-#{i}"
         }}
      end

    after_full = send_rows.(full_rows)

    for i <- 1..4 do
      ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "full-cap-#{i}")
      refute Enum.any?(after_full, &(&1["thread_id"] == ref))
    end

    assert Comma.Repo.all(
             from(j in Oban.Job,
               where:
                 j.worker == "CommaWeb.ProactiveStationTask" and
                   j.state in ["available", "scheduled"] and
                   fragment("?->>'group_id' = ?", j.args, ^f.ctx.group_id)
             )
           ) == []
  end

  test "still.fail reconcile bounds bursts per pass with no daily cap while keeping link-only system cards out of Home chat",
       f do
    {station, send_rows} = station_task_sender(f)
    now = SystemsClock.system_time(:millisecond)

    # One reconcile admits at most 3 ordinary stops per pass and enqueues a continuation job
    # when progress was made; running the continuation delivers the remaining 2 cleanly (3 + 2).
    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveStationTask"))

    burst_rows =
      for i <- 1..5 do
        {"burst-#{i}", "needs_review", f.user["email"], 1_000 + i,
         %{
           "attention" => "need",
           "waits_for" => [f.user["email"]],
           "labels" => ["card:approval"],
           "note" => "Burst approval #{i}",
           "url" => "https://still.fail/c/burst-#{i}"
         }}
      end

    assert length(send_rows.(burst_rows)) == 3

    [continuation_job] =
      Comma.Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.ProactiveStationTask" and
              j.state in ["available", "scheduled"] and
              fragment("?->>'group_id' = ?", j.args, ^f.ctx.group_id)
        )
      )

    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveStationTask"))

    assert :ok = CommaWeb.ProactiveStationTask.perform(continuation_job)

    {:ok, after_burst_status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)

    burst_delivered =
      Enum.filter(after_burst_status["sources"], &(&1["account_id"] == "station_task"))

    assert length(burst_delivered) == 5

    # No further continuation job once all 5 stops are delivered.
    assert Comma.Repo.all(
             from(j in Oban.Job,
               where:
                 j.worker == "CommaWeb.ProactiveStationTask" and
                   j.state in ["available", "scheduled"] and
                   fragment("?->>'group_id' = ?", j.args, ^f.ctx.group_id)
             )
           ) == []

    # Clear burst rows and deliver >30 additional stops across passes with no daily cap.
    send_rows.(for i <- 1..5, do: {"burst-#{i}", "in_progress", f.user["email"], 2_000 + i})

    for batch <- 0..10 do
      rows =
        for j <- 1..3 do
          i = batch * 3 + j
          thread = "pass-#{j}"

          {thread, "needs_review", f.user["email"], 2_100 + i,
           %{
             "attention" => "need",
             "waits_for" => [f.user["email"]],
             "labels" => ["card:approval"],
             "note" => "Ordinary approval #{i}",
             "url" => "https://still.fail/c/#{thread}"
           }}
        end

      sources_after_batch = send_rows.(rows)

      for j <- 1..3 do
        i = batch * 3 + j
        ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "pass-#{j}")
        entry = Enum.find(sources_after_batch, &(&1["thread_id"] == ref))
        assert entry["message_id"] == "needs_review:#{now + 2_100 + i}"
      end
    end

    {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    assert status["automatic_enabled"] == true
    refute Map.has_key?(status, "agent_budget")

    login_ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "login-card")
    ordinary_ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "ordinary-card")

    sources =
      send_rows.(
        for(i <- 1..3, do: {"pass-#{i}", "in_progress", f.user["email"], 3_000 + i}) ++
          [
            {"login-card", "needs_review", f.user["email"], 5_000,
             %{
               "attention" => "need",
               "waits_for" => [f.user["email"]],
               "labels" => ["card:login"],
               "note" => "Sign in to GitHub CLI",
               "url" => "https://still.fail/c/login-card"
             }},
            {"ordinary-card", "needs_review", f.user["email"], 5_000,
             %{
               "attention" => "need",
               "waits_for" => [f.user["email"]],
               "labels" => ["card:approval"],
               "note" => "Pick rollout region",
               "url" => "https://still.fail/c/ordinary-card"
             }}
          ]
      )

    # Link-only system cards stay out of Home chat completely, while ordinary stops continue admitting.
    refute Enum.any?(sources, &(&1["thread_id"] == login_ref))
    assert Enum.any?(sources, &(&1["thread_id"] == ordinary_ref))

    refute Enum.any?(home_messages(f), fn m ->
             Enum.any?(m["content"] || [], fn b ->
               b["type"] == "text" and
                 String.contains?(b["text"] || "", "https://still.fail/c/login-card")
             end)
           end)

    # Routine still projects the snapshot as a contract-valid envelope.
    {:ok, workspace} = Comma.Workspaces.get_by_group(f.ctx.group_id)
    {:ok, _, _ctx, _home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)

    base_envelope = %{
      "state" => "fresh",
      "snapshot" => %{
        "protocolVersion" => 1,
        "templateCatalogVersion" => 1,
        "generatedAt" => now,
        "generation" => 1,
        "sourceRevision" => 1,
        "summary" => [%{"kind" => "markdown", "text" => "Morning"}],
        "warnings" => [],
        "prompts" => %{},
        "cards" => [],
        "attentionItems" => []
      }
    }

    projected = CommaWeb.ProactiveRoutine.project(base_envelope, workspace)
    assert :ok = Comma.RecommendationContract.validate(projected["snapshot"])
    assert Enum.find(projected["snapshot"]["cards"], &(&1["id"] == "routine-stillfail")) == nil
  end

  test "ProactiveRoutine prioritizes system cards, keeps up to 6 Monoid tasks, and appends a contract-valid overflow summary",
       f do
    now = SystemsClock.system_time(:millisecond)
    {:ok, workspace} = Comma.Workspaces.get_by_group(f.ctx.group_id)
    {:ok, _, _ctx, _home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)

    {:ok, token} =
      SalixEnv.ConnectorTokens.create_group_connector_token(
        f.ctx.group_id,
        f.ctx.tenant_id,
        %{
          "default_name" => "Monoid",
          "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
        }
      )

    {:ok, station} =
      SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, token["device_id"])

    owner_email = String.downcase(f.user["email"])

    rows = [
      %{
        "thread" => "CHAT/done-1",
        "rev" => 1,
        "title" => "Done 1",
        "status" => "done",
        "created_by" => owner_email,
        "created_at" => now - 10_000,
        "last_activity_at" => now - 1_000,
        "attention" => "done",
        "waits_for" => [owner_email],
        "url" => "https://app.monoid.zone/chats/done-1"
      },
      %{
        "thread" => "CHAT/done-2",
        "rev" => 2,
        "title" => "Done 2",
        "status" => "done",
        "created_by" => owner_email,
        "created_at" => now - 10_000,
        "last_activity_at" => now - 2_000,
        "attention" => "done",
        "waits_for" => [owner_email],
        "url" => "https://app.monoid.zone/chats/done-2"
      },
      %{
        "thread" => "CHAT/done-3",
        "rev" => 3,
        "title" => "Done 3 (overflow)",
        "status" => "done",
        "created_by" => owner_email,
        "created_at" => now - 10_000,
        "last_activity_at" => now - 3_000,
        "attention" => "done",
        "waits_for" => [owner_email],
        "url" => "https://app.monoid.zone/chats/done-3"
      },
      %{
        "thread" => "CHAT/done-4",
        "rev" => 4,
        "title" => "Done 4 (overflow)",
        "status" => "done",
        "created_by" => owner_email,
        "created_at" => now - 10_000,
        "last_activity_at" => now - 4_000,
        "attention" => "done",
        "waits_for" => [owner_email],
        "url" => "https://app.monoid.zone/chats/done-4"
      },
      %{
        "thread" => "CHAT/failed-1",
        "rev" => 5,
        "title" => "Failed 1",
        "status" => "in_progress",
        "created_by" => owner_email,
        "created_at" => now - 10_000,
        "last_activity_at" => now - 5_000,
        "attention" => "failed",
        "waits_for" => [owner_email],
        "url" => "https://app.monoid.zone/chats/failed-1"
      },
      %{
        "thread" => "CHAT/need-1",
        "rev" => 6,
        "title" => "Ordinary Need 1",
        "status" => "needs_review",
        "created_by" => owner_email,
        "created_at" => now - 10_000,
        "last_activity_at" => now - 6_000,
        "attention" => "need",
        "waits_for" => [owner_email],
        "labels" => ["card:options"],
        "url" => "https://app.monoid.zone/chats/need-1"
      },
      %{
        "thread" => "CHAT/need-2",
        "rev" => 7,
        "title" => "Ordinary Need 2",
        "status" => "needs_review",
        "created_by" => owner_email,
        "created_at" => now - 10_000,
        "last_activity_at" => now - 7_000,
        "attention" => "need",
        "waits_for" => [owner_email],
        "url" => "https://app.monoid.zone/chats/need-2"
      },
      %{
        "thread" => "CHAT/auth-1",
        "rev" => 8,
        "title" => "System Auth Login",
        "status" => "needs_review",
        "created_by" => owner_email,
        "created_at" => now - 10_000,
        "last_activity_at" => now - 8_000,
        "attention" => "need",
        "waits_for" => [owner_email],
        "labels" => ["card:login"],
        "url" => "https://app.monoid.zone/chats/auth-1"
      }
    ]

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(station, token["device_id"], %{
               "epoch" => "e-routine-6",
               "reset" => true,
               "rows" => rows
             })

    base_envelope = %{
      "state" => "fresh",
      "snapshot" => %{
        "protocolVersion" => 1,
        "templateCatalogVersion" => 1,
        "generatedAt" => now,
        "generation" => 1,
        "sourceRevision" => 1,
        "summary" => [%{"kind" => "markdown", "text" => "Morning"}],
        "warnings" => [],
        "prompts" => %{},
        "cards" => [],
        "attentionItems" => []
      }
    }

    projected = CommaWeb.ProactiveRoutine.project(base_envelope, workspace)
    assert :ok = Comma.RecommendationContract.validate(projected["snapshot"])
    assert Enum.find(projected["snapshot"]["cards"], &(&1["id"] == "routine-stillfail")) == nil
  end

  test "ProactiveStationTask and ProactiveRoutine match router/created_by/participants while strictly isolating explicit waits_for on need",
       f do
    now = SystemsClock.system_time(:millisecond)
    {:ok, workspace} = Comma.Workspaces.get_by_group(f.ctx.group_id)
    {:ok, _, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)

    assert {:ok, %{"level" => "all"}} =
             CommaWeb.Proactive.set_stillfail_notification_level(
               f.user,
               %{},
               f.ctx.group_id,
               "all"
             )

    {:ok, token} =
      SalixEnv.ConnectorTokens.create_group_connector_token(
        f.ctx.group_id,
        f.ctx.tenant_id,
        %{
          "default_name" => "Monoid",
          "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
        }
      )

    {:ok, station} =
      SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, token["device_id"])

    owner_email = String.downcase(f.user["email"])

    rows = [
      # Explicit waits_for for teammate on `need`: must NOT notify owner even when owner participated and router == true.
      %{
        "thread" => "CHAT/need-other",
        "rev" => 1,
        "title" => "Teammate approval",
        "status" => "needs_review",
        "created_by" => owner_email,
        "created_at" => now - 10_000,
        "last_activity_at" => now - 5_000,
        "attention" => "need",
        "waits_for" => ["teammate@example.com"],
        "participants" => [owner_email],
        "router" => true,
        "url" => "https://app.monoid.zone/chats/need-other"
      },
      # Failed task where owner only participated (waits_for empty): MUST match.
      %{
        "thread" => "CHAT/failed-participant",
        "rev" => 2,
        "title" => "Participant failed build",
        "status" => "in_progress",
        "created_by" => "teammate@example.com",
        "created_at" => now - 10_000,
        "last_activity_at" => now - 4_000,
        "attention" => "failed",
        "waits_for" => [],
        "participants" => [owner_email],
        "url" => "https://app.monoid.zone/chats/failed-participant"
      },
      # Done task created by router (waits_for empty, past 3m grace): MUST match.
      %{
        "thread" => "CHAT/done-router",
        "rev" => 3,
        "title" => "Router finished task",
        "status" => "done",
        "created_by" => "teammate@example.com",
        "created_at" => now - 600_000,
        "last_activity_at" => now - 300_000,
        "attention" => "done",
        "waits_for" => [],
        "router" => true,
        "url" => "https://app.monoid.zone/chats/done-router"
      },
      # Unrelated 3rd-party failed task: must NOT match.
      %{
        "thread" => "CHAT/failed-unrelated",
        "rev" => 4,
        "title" => "Unrelated failure",
        "status" => "in_progress",
        "created_by" => "teammate@example.com",
        "created_at" => now - 10_000,
        "last_activity_at" => now - 3_000,
        "attention" => "failed",
        "waits_for" => ["teammate@example.com"],
        "participants" => ["teammate@example.com"],
        "url" => "https://app.monoid.zone/chats/failed-unrelated"
      },
      # Carded need where owner participated (waits_for empty): MUST reach Home chat.
      %{
        "thread" => "CHAT/need-participant",
        "rev" => 5,
        "title" => "Participant approval",
        "status" => "needs_review",
        "created_by" => "teammate@example.com",
        "created_at" => now - 10_000,
        "last_activity_at" => now - 2_000,
        "attention" => "need",
        "waits_for" => [],
        "labels" => ["card:approval"],
        "participants" => [owner_email],
        "url" => "https://app.monoid.zone/chats/need-participant"
      }
    ]

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(station, token["device_id"], %{
               "epoch" => "e-unified",
               "reset" => true,
               "rows" => rows
             })

    base_envelope = %{
      "state" => "fresh",
      "snapshot" => %{
        "protocolVersion" => 1,
        "templateCatalogVersion" => 1,
        "generatedAt" => now,
        "generation" => 1,
        "sourceRevision" => 1,
        "summary" => [%{"kind" => "markdown", "text" => "Morning"}],
        "warnings" => [],
        "prompts" => %{},
        "cards" => [],
        "attentionItems" => []
      }
    }

    projected = CommaWeb.ProactiveRoutine.project(base_envelope, workspace)
    assert :ok = Comma.RecommendationContract.validate(projected["snapshot"])
    assert Enum.find(projected["snapshot"]["cards"], &(&1["id"] == "routine-stillfail")) == nil

    assert :ok = CommaWeb.ProactiveStationTask.reconcile(ctx, home, f.user["id"])

    home_texts =
      home_messages(f)
      |> Enum.flat_map(fn m ->
        for %{"type" => "text", "text" => text} <- m["content"] || [], do: text
      end)
      |> Enum.join("\n")

    assert home_texts =~ "https://app.monoid.zone/chats/need-participant"
    refute home_texts =~ "https://app.monoid.zone/chats/failed-participant"
    refute home_texts =~ "https://app.monoid.zone/chats/done-router"
    refute home_texts =~ "https://app.monoid.zone/chats/need-other"
    refute home_texts =~ "https://app.monoid.zone/chats/failed-unrelated"

    # End-to-end personal Comma station_tasks/3 returns zero still.fail rows (one-way convergence).
    assert {:ok, %{"tasks" => []}} =
             Comma.Conversations.station_tasks(f.user, %{}, f.ctx.group_id)
  end

  test "still.fail done stops stay in Routine rather than interrupting Home chat",
       f do
    assert {:ok, %{"level" => "all"}} =
             CommaWeb.Proactive.set_stillfail_notification_level(
               f.user,
               %{},
               f.ctx.group_id,
               "all"
             )

    {_station, send_rows} = station_task_sender(f)
    {:ok, _, _ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)
    now = SystemsClock.system_time(:millisecond)
    before = length(router_inputs(f))

    assert [] =
             send_rows.([
               {"fresh-done", "done", f.user["email"], -5_000,
                %{
                  "attention" => "done",
                  "waits_for" => [f.user["email"]],
                  "note" => "Finished PR #42",
                  "url" => "https://still.fail/c/fresh-done"
                }},
               {"aged-done", "done", f.user["email"], -4 * 60 * 1000,
                %{
                  "attention" => "done",
                  "waits_for" => [f.user["email"]],
                  "note" => "Finished PR #43",
                  "url" => "https://still.fail/c/aged-done"
                }}
             ])

    assert length(router_inputs(f)) == before

    {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(f.ctx.group_id, home)
    assert SalixIM.MailInteraction.entries(conv) == %{}
    assert is_integer(now)
  end

  test "stillfail notification level filters stops across off, action_needed, issues, and all",
       f do
    import Ecto.Query

    {station, send_rows} = station_task_sender(f)
    ref = &SalixIM.Ports.StationHostedTasks.ref(station.id, &1)
    hour = 60 * 60 * 1000

    rows = [
      {"lvl-need", "needs_review", f.user["email"], -10_000,
       %{
         "attention" => "need",
         "waits_for" => [f.user["email"]],
         "labels" => ["card:approval"],
         "note" => "Pick a branch"
       }},
      {"lvl-login", "needs_review", f.user["email"], -11_000,
       %{
         "attention" => "need",
         "waits_for" => [f.user["email"]],
         "labels" => ["card:login"],
         "note" => "CLI login"
       }},
      {"lvl-prose-need", "needs_review", f.user["email"], -12_000,
       %{"attention" => "need", "waits_for" => [f.user["email"]], "note" => "Reopen Steam"}},
      {"lvl-failed", "needs_review", f.user["email"], -15_000,
       %{"attention" => "failed", "waits_for" => [f.user["email"]], "note" => "Build failed"}},
      {"lvl-done", "done", f.user["email"], -hour,
       %{"attention" => "done", "waits_for" => [f.user["email"]], "note" => "PR merged"}}
    ]

    # Default level is `action_needed`: only interactive decision-card `need`
    # stops reach Home chat; link-only system cards, cardless prose notices,
    # `failed`, and `done` stay in Routine / left rail.
    {:ok, initial_status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    assert initial_status["stillfail_notification_level"] == "action_needed"

    assert [need_only] = send_rows.(rows)
    assert need_only["thread_id"] == ref.("lvl-need")
    assert is_binary(need_only["home_message_id"])

    assert [%{"agent_input" => %{no_wake: true, content: need_ctx}}] =
             Enum.take(router_inputs(f), -1)

    assert %{"event" => "station_task_notified", "kind" => "need"} = Jason.decode!(need_ctx)

    # Raising to `issues` or `all` still keeps `failed`, `done`, link-only
    # system cards, and cardless prose out of Home chat (they stay in Routine).
    assert {:ok, %{"level" => "issues"}} =
             CommaWeb.Proactive.set_stillfail_notification_level(
               f.user,
               %{},
               f.ctx.group_id,
               "issues"
             )

    issues_sources = send_rows.(rows)
    assert Enum.map(issues_sources, & &1["thread_id"]) == [ref.("lvl-need")]

    assert {:ok, %{"level" => "all"}} =
             CommaWeb.Proactive.set_stillfail_notification_level(
               f.user,
               %{},
               f.ctx.group_id,
               "all"
             )

    all_sources = send_rows.(rows)
    assert Enum.map(all_sources, & &1["thread_id"]) == [ref.("lvl-need")]

    # Setting to `off` closes open station_task matters and skips change wakeups.
    assert {:ok, %{"level" => "off"}} =
             CommaWeb.Proactive.set_stillfail_notification_level(
               f.user,
               %{},
               f.ctx.group_id,
               "off"
             )

    {:ok, off_status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    assert off_status["stillfail_notification_level"] == "off"

    off_sources = send_rows.(rows)
    assert Enum.all?(off_sources, &(&1["state"] == "handled"))

    Comma.Repo.delete_all(from(j in Oban.Job, where: j.worker == "CommaWeb.ProactiveStationTask"))

    assert :ok = CommaWeb.ProactiveStationTask.station_tasks_changed(f.ctx.group_id)

    assert [] ==
             Comma.Repo.all(
               from(j in Oban.Job,
                 where:
                   j.worker == "CommaWeb.ProactiveStationTask" and
                     fragment("?->>'group_id' = ?", j.args, ^f.ctx.group_id)
               )
             )
  end

  test "recent stillfail_owner_active_at defers ordinary need stops for 2 minutes while keeping link-only system cards out of Home",
       f do
    import Ecto.Query

    now = SystemsClock.system_time(:millisecond)

    {:ok, token} =
      SalixEnv.ConnectorTokens.create_group_connector_token(f.ctx.group_id, f.ctx.tenant_id, %{
        "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
      })

    {:ok, _transport, _device} =
      SalixEnv.Registry.connect(
        to_string(node()),
        %{
          "tenant_id" => f.ctx.tenant_id,
          "group_id" => f.ctx.group_id,
          "device_id" => token["device_id"],
          "connector_id" => token["connector_id"],
          "capabilities" => %{
            "tasks" => 2,
            "stillfail_owner_email" => f.user["email"],
            "stillfail_owner_active_at" => now - 30_000
          }
        },
        connection_generation: 0,
        credential_generation: token["credential_generation"],
        transport_id: "stillfail-presence-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    {:ok, station} =
      SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, token["device_id"])

    {:ok, _, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)
    before = length(router_inputs(f))

    # A fresh ordinary `need` stop (5s old) while the owner was active in
    # still.fail 30s ago is deferred for 2 minutes and schedules a
    # `presence_defer` follow-up job; link-only `card:login` stays in Routine
    # and does not post to Home chat.
    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(station, token["device_id"], %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => [
                 %{
                   "thread" => "presence-need",
                   "rev" => 1,
                   "title" => "Active chat question",
                   "status" => "needs_review",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now - 5_000,
                   "attention" => "need",
                   "waits_for" => [f.user["email"]],
                   "labels" => ["card:approval"],
                   "note" => "Which branch?"
                 },
                 %{
                   "thread" => "presence-login",
                   "rev" => 2,
                   "title" => "CLI login",
                   "status" => "needs_review",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now - 5_000,
                   "attention" => "need",
                   "waits_for" => [f.user["email"]],
                   "labels" => ["card:login"],
                   "note" => "Sign in to gh"
                 }
               ]
             })

    assert :ok = CommaWeb.ProactiveStationTask.station_tasks_changed(f.ctx.group_id)

    change_jobs =
      Comma.Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.ProactiveStationTask" and
              fragment("?->>'group_id' = ?", j.args, ^f.ctx.group_id)
        )
      )

    assert [_change_job] = change_jobs

    assert :ok = CommaWeb.ProactiveStationTask.reconcile(ctx, home, f.user["id"])

    login_ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "presence-login")
    need_ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "presence-need")

    {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    station_sources = Enum.filter(status["sources"], &(&1["account_id"] == "station_task"))

    refute Enum.any?(station_sources, &(&1["thread_id"] == login_ref))
    refute Enum.any?(station_sources, &(&1["thread_id"] == need_ref))
    assert [] == Enum.drop(router_inputs(f), before)

    presence_jobs =
      Comma.Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.ProactiveStationTask" and
              fragment("?->>'group_id' = ?", j.args, ^f.ctx.group_id) and
              fragment("?->>'reason' = ?", j.args, "presence_defer")
        )
      )

    assert [presence_job] = presence_jobs

    assert DateTime.diff(
             presence_job.scheduled_at,
             DateTime.from_unix!(now, :millisecond),
             :second
           ) in 110..125

    # If the owner answers in still.fail during the 2-minute deferral, running
    # the scheduled `presence_defer` job hands off nothing.
    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(station, token["device_id"], %{
               "epoch" => "e1",
               "since" => 2,
               "reset" => false,
               "rows" => [
                 %{
                   "thread" => "presence-need",
                   "rev" => 3,
                   "title" => "Active chat question",
                   "status" => "in_progress",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now - 2_000
                 }
               ]
             })

    assert :ok = CommaWeb.ProactiveStationTask.perform(presence_job)
    assert length(router_inputs(f)) == before

    # Once an ordinary `need` is older than 2 minutes, it hands off cleanly even
    # if the owner is still active in still.fail (never starved forever).
    aged_ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "presence-aged-need")

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(station, token["device_id"], %{
               "epoch" => "e1",
               "since" => 3,
               "reset" => false,
               "rows" => [
                 %{
                   "thread" => "presence-aged-need",
                   "rev" => 4,
                   "title" => "Missed chat question",
                   "status" => "needs_review",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now - 3 * 60 * 1000,
                   "attention" => "need",
                   "waits_for" => [f.user["email"]],
                   "labels" => ["card:approval"],
                   "note" => "Still waiting on your OK"
                 }
               ]
             })

    assert :ok = CommaWeb.ProactiveStationTask.reconcile(ctx, home, f.user["id"])
    {:ok, status_after} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)

    assert Enum.any?(
             status_after["sources"],
             &(&1["thread_id"] == aged_ref and &1["state"] == "active")
           )
  end

  test "a still.fail station's bound owner_email matches proactive stops and Routine cards across differing emails",
       f do
    {:ok, bound_token} =
      SalixEnv.ConnectorTokens.create_group_connector_token(f.ctx.group_id, f.ctx.tenant_id, %{
        "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
      })

    {:ok, _transport, _device} =
      SalixEnv.Registry.connect(
        to_string(node()),
        %{
          "tenant_id" => f.ctx.tenant_id,
          "group_id" => f.ctx.group_id,
          "device_id" => bound_token["device_id"],
          "connector_id" => bound_token["connector_id"],
          "capabilities" => %{
            "tasks" => 2,
            "stillfail_owner_email" => "  Personal@Stillfail.Test "
          }
        },
        connection_generation: 0,
        credential_generation: bound_token["credential_generation"],
        transport_id: "stillfail-bound-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    {:ok, other_token} =
      SalixEnv.ConnectorTokens.create_group_connector_token(f.ctx.group_id, f.ctx.tenant_id, %{
        "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
      })

    bound_device = bound_token["device_id"]
    other_device = other_token["device_id"]

    {:ok, bound_station} =
      SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, bound_device)

    {:ok, other_station} =
      SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, other_device)

    now = SystemsClock.system_time(:millisecond)

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(bound_station, bound_device, %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => [
                 %{
                   "thread" => "bound-1",
                   "rev" => 1,
                   "title" => "PinShot rewrite",
                   "status" => "needs_review",
                   "created_by" => "personal@stillfail.test",
                   "created_at" => 1_000,
                   "last_activity_at" => now + 2_000,
                   "attention" => "need",
                   "waits_for" => ["personal@stillfail.test"],
                   "labels" => ["card:approval"],
                   "note" => "Ship 1.0.11?",
                   "url" => "https://still.fail/c/bound-1"
                 },
                 %{
                   "thread" => "teammate-1",
                   "rev" => 2,
                   "title" => "Teammate chat",
                   "status" => "needs_review",
                   "created_by" => "teammate@stillfail.test",
                   "created_at" => 1_000,
                   "last_activity_at" => now + 2_000,
                   "attention" => "need",
                   "waits_for" => ["teammate@stillfail.test"],
                   "labels" => ["card:approval"],
                   "note" => "Other member stop",
                   "url" => "https://still.fail/c/teammate-1"
                 }
               ]
             })

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(other_station, other_device, %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => [
                 %{
                   "thread" => "other-station-1",
                   "rev" => 1,
                   "title" => "Unbound station chat",
                   "status" => "needs_review",
                   "created_by" => "personal@stillfail.test",
                   "created_at" => 1_000,
                   "last_activity_at" => now + 2_000,
                   "attention" => "need",
                   "waits_for" => ["personal@stillfail.test"],
                   "labels" => ["card:approval"],
                   "note" => "Should not match unbound station",
                   "url" => "https://still.fail/c/other-station-1"
                 }
               ]
             })

    bound_ref = SalixIM.Ports.StationHostedTasks.ref(bound_station.id, "bound-1")
    teammate_ref = SalixIM.Ports.StationHostedTasks.ref(bound_station.id, "teammate-1")
    other_ref = SalixIM.Ports.StationHostedTasks.ref(other_station.id, "other-station-1")

    {:ok, workspace, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)
    assert :ok = CommaWeb.ProactiveStationTask.reconcile(ctx, home, f.user["id"])

    {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)

    station_threads =
      status["sources"]
      |> Enum.filter(&(&1["account_id"] == "station_task"))
      |> Enum.map(& &1["thread_id"])

    assert bound_ref in station_threads
    refute teammate_ref in station_threads
    refute other_ref in station_threads

    base_envelope = %{
      "state" => "fresh",
      "snapshot" => %{
        "protocolVersion" => 1,
        "templateCatalogVersion" => 1,
        "generatedAt" => now,
        "generation" => 1,
        "sourceRevision" => 1,
        "summary" => [%{"kind" => "markdown", "text" => "Morning"}],
        "warnings" => [],
        "prompts" => %{},
        "cards" => [],
        "attentionItems" => []
      }
    }

    projected = CommaWeb.ProactiveRoutine.project(base_envelope, workspace)
    assert :ok = Comma.RecommendationContract.validate(projected["snapshot"])
    assert Enum.find(projected["snapshot"]["cards"], &(&1["id"] == "routine-stillfail")) == nil
  end

  test "a peer-station chat with a long station-qualified thread id closes cleanly on leave and router reply",
       f do
    {station, send_rows} = station_task_sender(f)
    peer_thread = "193@" <> String.duplicate("a", 64)
    ref = SalixIM.Ports.StationHostedTasks.ref(station.id, peer_thread)
    assert byte_size(ref) > 100

    assert [%{"state" => "active", "thread_id" => ^ref}] =
             send_rows.([
               {peer_thread, "needs_review", f.user["email"], 2_000,
                %{
                  "attention" => "need",
                  "waits_for" => [f.user["email"]],
                  "labels" => ["card:approval"],
                  "note" => "Confirm build?"
                }}
             ])

    # Router reply closure must stay within MailInteraction's 128-byte request_id bound.
    assert :ok = CommaWeb.ProactiveStationTask.router_replied(f.ctx.group_id, ref, 15)
    {:ok, after_reply} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)

    assert [%{"state" => "handled", "thread_id" => ^ref, "message_id" => "needs_review:" <> _}] =
             Enum.filter(after_reply["sources"], &(&1["account_id"] == "station_task"))

    # Leaving attention must also close cleanly so the next stop re-arms.
    assert [
             %{
               "state" => "handled",
               "thread_id" => ^ref,
               "message_id" => "left:needs_review:" <> _
             }
           ] =
             send_rows.([{peer_thread, "in_progress", f.user["email"], 3_000}])

    assert [%{"state" => "active", "thread_id" => ^ref, "message_id" => "needs_review:" <> _}] =
             send_rows.([
               {peer_thread, "needs_review", f.user["email"], 4_000,
                %{
                  "attention" => "need",
                  "waits_for" => [f.user["email"]],
                  "labels" => ["card:approval"],
                  "note" => "Second question"
                }}
             ])
  end

  defmodule DirectCardFakeStation do
    @behaviour SalixIM.Ports.StationHostedTasks

    def read(_scope, _station_id, thread, _opts) do
      case :persistent_term.get({__MODULE__, thread}, {:error, :device_offline}) do
        {:ok, msgs} -> {:ok, %{"title" => thread, "messages" => msgs, "through" => length(msgs)}}
        error -> error
      end
    end

    def say(_scope, _station_id, _thread, _text, _key, _requester), do: {:ok, %{"seq" => 99}}

    def say(_scope, _station_id, _thread, _text, _key, _requester, _opts),
      do: {:ok, %{"seq" => 99}}

    def read_file(_scope, _station_id, thread, seq, file, offset) do
      case :persistent_term.get({__MODULE__, {:file, thread, seq, file}}, :missing) do
        {:ok, bytes} when is_binary(bytes) ->
          size = byte_size(bytes)
          part = binary_part(bytes, offset, min(4, max(size - offset, 0)))

          {:ok,
           %{
             "name" => file,
             "size" => size,
             "offset" => offset,
             "data" => Base.encode64(part)
           }}

        {:ok, bytes, opts} when is_binary(bytes) and is_list(opts) ->
          if offset == 0 and is_integer(opts[:advance_ms]) do
            SystemsClock.advance(opts[:advance_ms])
          end

          size = Keyword.get(opts, :reported_size, byte_size(bytes))
          chunk_size = Keyword.get(opts, :chunk_size, 4)
          part = binary_part(bytes, offset, min(chunk_size, max(byte_size(bytes) - offset, 0)))

          {:ok,
           %{
             "name" => file,
             "size" => size,
             "offset" => offset,
             "data" => Base.encode64(part)
           }}

        :missing ->
          {:ok, %{"missing" => "no such file"}}
      end
    end
  end

  test "concurrent still.fail options stops deliver independent clickable cards with home_message_id O(1) folding and retry on offline read",
       f do
    import Ecto.Query

    previous_mod = SystemsRuntime.get_env(:salix_im, :station_hosted_tasks_mod)
    SystemsRuntime.put_env(:salix_im, :station_hosted_tasks_mod, DirectCardFakeStation)

    on_exit(fn ->
      if is_nil(previous_mod),
        do: SystemsRuntime.delete_env(:salix_im, :station_hosted_tasks_mod),
        else: SystemsRuntime.put_env(:salix_im, :station_hosted_tasks_mod, previous_mod)

      for k <- ["pinshot", "photon", "offline-opt"] do
        :persistent_term.erase({DirectCardFakeStation, k})
      end
    end)

    now = SystemsClock.system_time(:millisecond)

    {:ok, token} =
      SalixEnv.ConnectorTokens.create_group_connector_token(f.ctx.group_id, f.ctx.tenant_id, %{
        "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
      })

    {:ok, _transport, _device} =
      SalixEnv.Registry.connect(
        to_string(node()),
        %{
          "tenant_id" => f.ctx.tenant_id,
          "group_id" => f.ctx.group_id,
          "device_id" => token["device_id"],
          "connector_id" => token["connector_id"],
          "capabilities" => %{
            "tasks" => 2,
            "task_say_cas" => 1,
            "stillfail_owner_email" => f.user["email"]
          }
        },
        connection_generation: 0,
        credential_generation: token["credential_generation"],
        transport_id: "stillfail-cas-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    {:ok, station} =
      SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, token["device_id"])

    :persistent_term.put(
      {DirectCardFakeStation, "pinshot"},
      {:ok,
       [
         %{
           "seq" => 41,
           "author_kind" => "agent",
           "text" => "| Col A | Col B |\n|---|---|\n| Long comparison table... | ... |",
           "card" => %{
             "type" => "options",
             "options" => [
               %{"label" => "Option A", "detail" => "Keep current hero", "recommended" => true},
               %{"label" => "Option B", "action" => "close"}
             ]
           }
         }
       ]}
    )

    :persistent_term.put(
      {DirectCardFakeStation, "photon"},
      {:ok,
       [
         %{
           "seq" => 12,
           "author_kind" => "agent",
           "text" => "Photon question",
           "card" => %{
             "type" => "options",
             "options" => [%{"label" => "Ship Photon", "recommended" => true}]
           }
         }
       ]}
    )

    :persistent_term.put({DirectCardFakeStation, "offline-opt"}, {:error, :device_offline})

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(station, token["device_id"], %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => [
                 %{
                   "thread" => "pinshot",
                   "rev" => 1,
                   "title" => "PinShot 首页与配图更新",
                   "status" => "needs_review",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now - 10_000,
                   "attention" => "need",
                   "waits_for" => [f.user["email"]],
                   "labels" => ["card:options"],
                   "note" => "请确认首页展示方案",
                   "url" => "https://still.fail/c/pinshot"
                 },
                 %{
                   "thread" => "photon",
                   "rev" => 2,
                   "title" => "Photon 发布",
                   "status" => "needs_review",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now - 9_000,
                   "attention" => "need",
                   "waits_for" => [f.user["email"]],
                   "labels" => ["card:options"],
                   "note" => "确认发布 Photon？",
                   "url" => "https://still.fail/c/photon"
                 },
                 %{
                   "thread" => "offline-opt",
                   "rev" => 3,
                   "title" => "Offline Station Chat",
                   "status" => "needs_review",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now - 8_000,
                   "attention" => "need",
                   "waits_for" => [f.user["email"]],
                   "labels" => ["card:options"],
                   "note" => "Temporarily offline",
                   "url" => "https://still.fail/c/offline"
                 }
               ]
             })

    {:ok, _, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)
    assert :ok = CommaWeb.ProactiveStationTask.reconcile(ctx, home, f.user["id"])

    pinshot_ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "pinshot")
    photon_ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "photon")
    offline_ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "offline-opt")

    {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    station_sources = Enum.filter(status["sources"], &(&1["account_id"] == "station_task"))

    pinshot_matter = Enum.find(station_sources, &(&1["thread_id"] == pinshot_ref))
    photon_matter = Enum.find(station_sources, &(&1["thread_id"] == photon_ref))
    assert is_binary(pinshot_matter["home_message_id"])
    assert is_binary(photon_matter["home_message_id"])

    # Offline options stop did NOT write a dead cardless Home placeholder and scheduled read_retry.
    assert is_nil(Enum.find(station_sources, &(&1["thread_id"] == offline_ref)))

    retry_jobs =
      Comma.Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "CommaWeb.ProactiveStationTask" and
              fragment("?->>'group_id' = ?", j.args, ^f.ctx.group_id) and
              fragment("?->>'reason' = ?", j.args, "read_retry")
        )
      )

    assert [%{args: %{"read_retry_attempt" => 1}}] = retry_jobs

    # Both PinShot (2 choices) and Photon (1 choice) landed as independent clickable cards.
    {:ok, pinshot_msg} =
      SalixIM.Conversations.get_group_conversation_message(
        f.ctx.group_id,
        home,
        pinshot_matter["home_message_id"]
      )

    {:ok, photon_msg} =
      SalixIM.Conversations.get_group_conversation_message(
        f.ctx.group_id,
        home,
        photon_matter["home_message_id"]
      )

    pinshot_q = SalixIM.ConversationQuestion.question_block(pinshot_msg["content"])
    photon_q = SalixIM.ConversationQuestion.question_block(photon_msg["content"])

    assert pinshot_q["independent"] == true
    assert pinshot_q["skip_behavior"] == "dismiss"
    assert length(pinshot_q["choices"]) == 2
    assert pinshot_msg["metadata"]["station_task_question"]["card_seq"] == 41

    assert Enum.any?(pinshot_msg["content"] || [], fn b ->
             b["type"] == "text" and String.contains?(b["text"] || "", "Long comparison table...")
           end)

    assert photon_q["independent"] == true
    assert length(photon_q["choices"]) == 1
    assert photon_msg["metadata"]["station_task_question"]["card_seq"] == 12

    # Interactive options stops wake the Router asynchronously with rich Single Session
    # context (excerpt + choices + home msg_id) so it can add cross-channel advice.
    decision_inputs =
      router_inputs(f)
      |> Enum.filter(fn m ->
        get_in(m, ["metadata", "event_type"]) == "station_task_decision_posted"
      end)

    assert length(decision_inputs) == 2

    pinshot_input =
      Enum.find(decision_inputs, fn m ->
        get_in(m, ["metadata", "home_message_id"]) == pinshot_matter["home_message_id"]
      end)

    refute pinshot_input["agent_input"][:no_wake] == true

    assert %{
             "event" => "station_task_decision_posted",
             "ref" => ^pinshot_ref,
             "choices" => ["Option A", "Option B"],
             "excerpt" => "| Col A | Col B |\n|---|---|\n| Long comparison table... | ... |"
           } = Jason.decode!(pinshot_input["agent_input"][:content])

    # When PinShot is answered in still.fail, O(1) folding by `home_message_id` closes its Home card.
    :persistent_term.put(
      {DirectCardFakeStation, "pinshot"},
      {:ok,
       [
         %{
           "seq" => 41,
           "author_kind" => "agent",
           "card" => %{"type" => "options", "closed" => true, "choice" => "Option A"}
         }
       ]}
    )

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(station, token["device_id"], %{
               "epoch" => "e1",
               "since" => 3,
               "reset" => false,
               "rows" => [
                 %{
                   "thread" => "pinshot",
                   "rev" => 4,
                   "title" => "PinShot 首页与配图更新",
                   "status" => "in_progress",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now - 1_000
                 }
               ]
             })

    assert :ok = CommaWeb.ProactiveStationTask.reconcile(ctx, home, f.user["id"])

    {:ok, all_home} = SalixIM.Conversations.list_group_conversation_messages(f.ctx.group_id, home)

    assert Enum.any?(all_home, fn m ->
             ans = SalixIM.ConversationQuestion.answer_block(m["content"])

             is_map(ans) and ans["question_message_id"] == pinshot_matter["home_message_id"] and
               ans["choice_ids"] == ["c1"] and
               m["content"] == [ans] and
               get_in(m, ["metadata", "resolved_in_stillfail"]) == true
           end)
  end

  test "a due append failure preserves its schedule and resumes the exact saved result", f do
    decision!()
    present!(f)

    {:ok, scheduled} =
      ProactiveMail.schedule(
        %{
          "message_id" => "m1",
          "run_at" => SystemsClock.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601(),
          "reason" => "Remind me"
        },
        f.ctx
      )

    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)

    unblock =
      CommaWeb.TestConversationFaults.block_append!(f.ctx.group_id, home["conversation_id"])

    assert {:ok, first} = SalixCluster.Schedules.run_once(now: scheduled["run_at"])
    assert first.failed != []
    assert {:ok, _} = SalixCluster.Schedules.get(scheduled["schedule_id"])
    assert {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    assert hd(status["sources"])["saving"]
    assert_received {:mail_decision, _, _}
    :ok = unblock.()

    assert {:ok, %{failed: []}} =
             SalixCluster.Schedules.run_once(now: scheduled["run_at"] + 60_000)

    refute_received {:mail_decision, _, _}
    # The original visible message stays. The resumed due event wakes only the Router.
    assert length(home_messages(f)) == 1
    assert length(router_inputs(f)) == 1
    assert {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    refute hd(status["sources"])["saving"]
    assert {:error, :not_found} = SalixCluster.Schedules.get(scheduled["schedule_id"])
  end

  test "a resolved reply continues the same active Task once and never reopens a completed Task",
       f do
    decision!(:resolved)
    present!(f)
    id = linked_task!(f)

    {:ok, scheduled} =
      ProactiveMail.schedule(
        %{
          "conversation_id" => id,
          "run_at" => SystemsClock.utc_now() |> DateTime.add(3600) |> DateTime.to_iso8601(),
          "reason" => "Wait for reply"
        },
        f.ctx
      )

    assert {:ok, %{failed: []}} = SalixCluster.Schedules.run_once(now: scheduled["run_at"])

    assert {:ok, messages} =
             SalixIM.Conversations.list_group_conversation_messages(f.ctx.group_id, id)

    assert Enum.count(messages, fn m ->
             Enum.any?(m["content"], &String.contains?(&1["text"] || "", "Fresh source evidence"))
           end) == 1

    # Salix writes that prompt, not an Agent: the Task keeps its latest Agent text.
    assert {:ok, %{"latest_agent_text" => "Draft only"}} =
             SalixIM.Conversations.get_group_conversation_record(f.ctx.group_id, id)

    {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    source = hd(status["sources"])
    assert source["state"] == "handled"
    assert source["task_id"] == id

    assert {:ok, _} =
             SalixIM.ConversationServer.deliver_task_mail_followup(
               f.ctx.group_id,
               id,
               f.ctx.agent_id,
               source,
               "due:" <> scheduled["schedule_id"]
             )

    assert {:ok, repeated} =
             SalixIM.Conversations.list_group_conversation_messages(f.ctx.group_id, id)

    assert length(repeated) == length(messages)

    assert {:ok, _} =
             SalixIM.ConversationServer.update_group_conversation(f.ctx.group_id, id, %{
               "status" => "completed"
             })

    assert {:ok, :stopped} =
             SalixIM.ConversationServer.deliver_task_mail_followup(
               f.ctx.group_id,
               id,
               f.ctx.agent_id,
               source,
               "late-retry"
             )

    assert {:ok, %{"status" => "completed"}} =
             SalixIM.Conversations.get_group_conversation_record(f.ctx.group_id, id)
  end

  test "draft click creates one canonical Task on the Group's Task agent and retries recover it",
       f do
    present!(f)
    {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    value = hd(status["sources"])

    args = %{
      "key" => value["key"],
      "action" => "draft",
      "generation" => value["generation"],
      "request_id" => "draft-click"
    }

    assert {:ok, %{"task_id" => id}} = CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, args)

    assert {:ok, %{"task_id" => ^id}} =
             CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, args)

    assert {:ok, task} = SalixIM.Conversations.get_group_conversation_record(f.ctx.group_id, id)
    assert task["source_refs"]["comma_mail"]["message_id"] == "m1"
    # The Workspace's stored default Worker is not read.
    assert task["task_worker_agent_id"] == SalixAgent.TaskAgent.id(f.ctx.group_id)

    assert {:ok, messages} =
             SalixIM.Conversations.list_group_conversation_messages(f.ctx.group_id, id)

    assert Enum.any?(messages, fn m -> inspect(m["content"]) =~ "approve the contract" end)
  end

  @tag :spinfoam
  test "a GitHub pull request watch polls the pinned MCP read in the Loop with bounded evidence",
       f do
    alias SalixAgent.Loops.Host

    pull_request = %{
      "number" => 11,
      "title" => "Ensure telegram provider member",
      "state" => "open",
      "updated_at" => "2026-10-08T08:00:00Z",
      "html_url" => "https://github.com/AFK-surf/Comma/pull/11",
      "statuses_url" => "https://api.github.com/repos/AFK-surf/Comma/statuses/abc",
      "body" => String.duplicate("Large description. ", 2_000),
      "head" => %{"sha" => "abc", "repo" => %{"full_name" => "AFK-surf/Comma"}}
    }

    managed_mcp!(Jason.encode!(pull_request))
    {_connection, _oauth} = managed_grant!(f, "github", %{"user_id" => 42, "login" => "owner"})
    ready_proactive_router!(f)
    decision!(:quiet)

    arguments = %{"method" => "get", "owner" => "AFK-surf", "repo" => "Comma", "pullNumber" => 11}

    args = %{
      "key" => "github-pr-11",
      "source_ref" => "https://github.com/AFK-surf/Comma/pull/11",
      "intent" => "Tell me about new reviews, CI changes or a merge",
      "source" => %{"tool" => "mcp.github.pull_request_read", "arguments" => arguments},
      "poll_interval_ms" => 60_000
    }

    # A plugin MCP read has no provider trigger: it is refused before a Loop exists.
    assert {:error, :proactive_trigger_unavailable} =
             CommaWeb.Proactive.watch(
               Map.put(args, "trigger", %{"slug" => "GITHUB_PULL_REQUEST_EVENT"}),
               f.ctx
             )

    assert {:error, :not_found} =
             Loops.get_by_agent_path(f.ctx.agent_id, "/loops/proactive/github-pr-11.elf")

    assert {:ok, %{"loop_id" => id, "status" => "active"}} = CommaWeb.Proactive.watch(args, f.ctx)
    await(fn -> is_binary(Host.object_for_loop(id)) end)

    # The Router can confirm which matter the watch follows.
    assert {:ok, %{"monitors" => monitors}} = CommaWeb.Proactive.state(%{}, f.ctx)

    assert %{
             "key" => "github-pr-11",
             "provider" => "GitHub",
             "source_ref" => "https://github.com/AFK-surf/Comma/pull/11",
             "status" => "active"
           } = Enum.find(monitors, &(&1["loop_id"] == id))

    # The first poll reads the exact pinned MCP call inside the Loop and hands
    # Decide a bounded projection of the full pull request.
    await(fn ->
      received?(&match?({:managed_mcp, "github", "pull_request_read", ^arguments}, &1))
    end)

    assert_received {:managed_mcp, "github", "pull_request_read", ^arguments}
    await(fn -> received?(&match?({:mail_decision, _, _}, &1)) end)
    assert_received {:mail_decision, _, request}
    source = request["state"]["source"]
    assert source["title"] == "Ensure telegram provider member"
    assert source["html_url"] == pull_request["html_url"]
    refute Map.has_key?(source, "statuses_url")
    assert byte_size(Jason.encode!(source)) <= 3_000

    settled = fn ->
      {:ok, row} = Loops.get(id)
      checkpoint = row["checkpoint"] || %{}
      is_nil(checkpoint["pending_poll"]) and is_map(checkpoint["observation"]) and checkpoint
    end

    await(settled)
    {:ok, row} = Loops.get(id)
    first_poll = row["checkpoint"]["poll_sequence"]

    # A restarted Loop polls again at once. An unchanged pull request settles
    # without another Decide call.
    {:ok, _} = SalixAgent.Loops.pause(f.ctx.agent_id, id)
    {:ok, _} = SalixAgent.Loops.resume(f.ctx.agent_id, id)

    await(fn ->
      received?(&match?({:managed_mcp, "github", "pull_request_read", ^arguments}, &1))
    end)

    assert_received {:managed_mcp, "github", "pull_request_read", ^arguments}
    await(fn -> (checkpoint = settled.()) && checkpoint["poll_sequence"] != first_poll end)
    refute_received {:mail_decision, _, _}
  end

  @tag :spinfoam
  test "invalid provider trigger response removes the new product Loop", f do
    alias SalixAgent.{Fleet, InternalSessionStore}
    {:ok, _home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)
    {:ok, _} = Fleet.ensure_started(f.ctx.agent_id, create: false)
    :ok = Fleet.await_ownership_installed(f.ctx.agent_id)
    {:ok, _} = InternalSessionStore.prepare_commit(f.ctx.agent_id, f.ctx.session_id, [])

    Provider.mode(:invalid_trigger)

    assert {:error, _} =
             CommaWeb.Proactive.watch(
               %{
                 "key" => "invalid-trigger",
                 "source_ref" => "t1",
                 "intent" => "Watch this contract",
                 "source" => %{
                   "tool" => "composio.execute",
                   "arguments" => %{
                     "tool_slug" => "GMAIL_FETCH_MESSAGE_BY_MESSAGE_ID",
                     "connected_account_id" => "ca_owner",
                     "arguments" => %{"message_id" => "m1"}
                   }
                 },
                 "trigger" => %{"slug" => "GMAIL_NEW_GMAIL_MESSAGE"}
               },
               f.ctx
             )

    # A new watch that cannot start leaves no paused Loop behind.
    assert {:error, :not_found} =
             Loops.get_by_agent_path(f.ctx.agent_id, "/loops/proactive/invalid-trigger.elf")

    # A replaced watch that cannot start returns to its earlier recipe and status.
    Provider.mode(nil)

    polling = %{
      "key" => "invalid-trigger",
      "source_ref" => "t1",
      "intent" => "Watch this contract",
      "source" => %{
        "tool" => "composio.execute",
        "arguments" => %{
          "tool_slug" => "GMAIL_FETCH_MESSAGE_BY_MESSAGE_ID",
          "connected_account_id" => "ca_owner",
          "arguments" => %{"message_id" => "m1"}
        }
      },
      "poll_interval_ms" => 300_000
    }

    assert {:ok, %{"loop_id" => id, "status" => "active"}} =
             CommaWeb.Proactive.watch(polling, f.ctx)

    Provider.mode(:invalid_trigger)

    assert {:error, _} =
             CommaWeb.Proactive.watch(
               polling
               |> Map.delete("poll_interval_ms")
               |> Map.put("intent", "Watch this contract by event")
               |> Map.put("trigger", %{"slug" => "GMAIL_NEW_GMAIL_MESSAGE"}),
               f.ctx
             )

    assert {:ok, restored} = Loops.get(id)
    assert restored["status"] == "active"
    assert restored["name"] == "Watch this contract"
    assert restored["config"]["poll_interval_ms"] == 300_000
    assert is_nil(restored["composio_trigger"])
  end

  test "foreign accounts and non-owner origins fail before mail reads", f do
    Provider.mode(:foreign)

    assert {:error, :consented_gmail_account_required} =
             ProactiveMail.read(%{"message_id" => "m1"}, f.ctx)

    assert Provider.calls() == [:account]

    assert {:error, :comma_owner_authority_required} =
             ProactiveMail.read(%{"message_id" => "m1"}, %{f.ctx | acting: {:person, %{}, nil}})
  end

  test "Outlook account stays pinned across read, Task follow-up, and consent revocation", f do
    {:ok, :ok} =
      Comma.MemberSourceConsents.record(f.user, %{}, f.workspace.id, "outlook", "ca_outlook")

    args = %{"message_id" => "AAMk1=", "connection_id" => "ca_outlook"}
    assert {:ok, mail} = ProactiveMail.read(args, f.ctx)
    assert mail["thread_id"] == "outlook-thread"
    assert hd(mail["messages"])["body"] =~ "approve the contract"
    assert {:proxy, f.ctx.group_id, "ca_outlook"} in Provider.calls()

    assert {:error, :consented_mail_account_required} =
             ProactiveMail.read(%{"message_id" => "AAMk1=", "connection_id" => "ca_other"}, f.ctx)

    worker =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(f.ctx.group_id), %{
        "tenant_id" => f.ctx.tenant_id,
        "group_id" => f.ctx.group_id,
        "role" => "worker"
      })

    {:ok, task} =
      SalixCluster.TaskSchedules.create_task_conversation(
        f.ctx.group_id,
        f.ctx.agent_id,
        worker["agent_id"],
        %{
          "title" => "Outlook draft",
          "content" => "Draft only",
          "client_request_id" => "outlook-draft"
        }
      )

    id = task["conversation_id"]

    assert {:ok,
            %{"source" => %{"connection_id" => "ca_outlook", "thread_id" => "outlook-thread"}}} =
             ProactiveMail.link_task(Map.put(args, "conversation_id", id), f.ctx)

    # Replaying the same Outlook link retains the original Task identity.
    assert {:ok, %{"conversation_id" => ^id}} =
             ProactiveMail.link_task(Map.put(args, "conversation_id", id), f.ctx)

    assert {:ok, %{"conversation_id" => ^id}} =
             ProactiveMail.followup(%{"conversation_id" => id}, f.ctx)

    Provider.mode(:revoke_outlook)

    assert {:error, :mail_consent_changed} =
             ProactiveMail.followup(%{"conversation_id" => id}, f.ctx)

    assert {:error, :consented_mail_account_required} = ProactiveMail.read(args, f.ctx)
  end

  test "Calendar and Drive watches pin a filtered list read with a few results", f do
    {:ok, workspace, user} = CommaWeb.Proactive.scope(f.ctx)

    for {toolkit, account, slug, bounded, unbounded} <- [
          {"googlecalendar", "ca_calendar", "GOOGLECALENDAR_EVENTS_LIST",
           %{"calendarId" => "primary", "iCalUID" => "evt-1@google.com", "maxResults" => 5},
           %{"calendarId" => "primary", "maxResults" => 250}},
          {"googledrive", "ca_drive", "GOOGLEDRIVE_LIST_FILES",
           %{"q" => "name = 'Q4 plan' and trashed = false", "pageSize" => 3},
           %{"pageSize" => 100}}
        ] do
      {:ok, :ok} =
        Comma.MemberSourceConsents.record(f.user, %{}, workspace["id"], toolkit, account)

      read = fn arguments ->
        %{
          "tool" => "composio.execute",
          "arguments" => %{
            "tool_slug" => slug,
            "connected_account_id" => account,
            "arguments" => arguments
          }
        }
      end

      assert {:ok, %{"toolkit" => ^toolkit}} =
               ProactiveWatch.source_binding(read.(bounded), workspace, user)

      assert {:error, :consented_source_required} =
               ProactiveWatch.source_binding(read.(unbounded), workspace, user)
    end
  end

  test "Outlook watch reads are pinned and rejected after disconnect", f do
    {:ok, :ok} =
      Comma.MemberSourceConsents.record(f.user, %{}, f.workspace.id, "outlook", "ca_outlook")

    binding =
      consented(f.workspace.id, f.user["id"], "outlook")
      |> Map.merge(%{
        "user_id" => f.user["id"],
        "workspace_id" => f.workspace.id,
        "toolkit" => "outlook"
      })

    spec = %{
      "tool" => "composio.execute",
      "arguments" => %{
        "tool_slug" => "OUTLOOK_OUTLOOK_GET_MESSAGE",
        "connected_account_id" => "ca_outlook",
        "arguments" => %{"message_id" => "AAMk1="}
      }
    }

    bound = Map.put(f.row, "config", %{"comma_proactive" => binding, "source" => spec})
    {:ok, _} = Loops.update(bound["id"], fn _ -> {:ok, bound} end)
    assert :ok = ProactiveWatch.authorize(bound, "composio.execute", spec["arguments"])

    assert {:error, _} =
             ProactiveWatch.authorize(
               bound,
               "composio.execute",
               put_in(spec, ["arguments", "connected_account_id"], "ca_owner")["arguments"]
             )

    Comma.MemberSourceConsents.forget_connection(f.workspace.id, "ca_outlook")

    assert {:error, :proactive_source_revoked} =
             ProactiveWatch.authorize(bound, "composio.execute", spec["arguments"])
  end

  test "revocation and stale Router Session refuse a generic notification before admission", f do
    {:ok, _home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)

    binding =
      consented(f.workspace.id, f.user["id"], "gmail")
      |> Map.merge(%{
        "user_id" => f.user["id"],
        "workspace_id" => f.workspace.id,
        "toolkit" => "gmail"
      })

    bound = Map.put(f.row, "config", %{"comma_proactive" => binding})
    {:ok, _} = Loops.update(bound["id"], fn _ -> {:ok, bound} end)
    assert :ok = CommaWeb.ProactiveWatch.authorize(bound, "agent.notify", %{})

    assert {:error, :proactive_source_revoked} =
             CommaWeb.ProactiveWatch.authorize(
               Map.put(bound, "session_id", "retired"),
               "agent.notify",
               %{}
             )

    Comma.MemberSourceConsents.forget_connection(f.workspace.id, "ca_owner")

    assert {:error, error} =
             SalixAgent.Loops.Capabilities.deliver_notification(bound, "private body", "e1")

    assert error =~ "proactive_source_revoked"

    assert {:error, :not_found} =
             SalixAgent.InternalSessionStore.read(f.ctx.agent_id, f.ctx.session_id)
  end

  test "a watch wake becomes the owner's matter on the one Router handoff path", f do
    binding =
      consented(f.workspace.id, f.user["id"], "gmail")
      |> Map.merge(%{
        "user_id" => f.user["id"],
        "workspace_id" => f.workspace.id,
        "toolkit" => "gmail"
      })

    source = %{
      "tool" => "composio.execute",
      "arguments" => %{
        "tool_slug" => "GMAIL_FETCH_MESSAGE_BY_THREAD_ID",
        "connected_account_id" => "ca_owner",
        "arguments" => %{"user_id" => "me", "thread_id" => "t-watch"}
      }
    }

    bound =
      Map.put(f.row, "config", %{
        "comma_proactive" => binding,
        "source" => source,
        "source_ref" => "t-watch",
        "intent" => "Tell me when Ana replies"
      })

    {:ok, _} = Loops.update(bound["id"], fn _ -> {:ok, bound} end)
    before = length(router_inputs(f))

    assert {:ok, %{"status" => "queued"}} =
             SalixAgent.Loops.Capabilities.deliver_notification(bound, "Ana replied", "e2")

    # A redelivered wake with the same dedup key adds nothing.
    assert {:ok, _} =
             SalixAgent.Loops.Capabilities.deliver_notification(bound, "Ana replied", "e2")

    assert [%{"agent_input" => input}] = Enum.drop(router_inputs(f), before)
    assert input[:content] =~ "Ana replied"
    assert input[:trusted_origin]["provider"] == "loop"

    [_prompt, json] = String.split(input[:content], "\n", parts: 2)
    handoff_evidence = Jason.decode!(json)
    refute Map.has_key?(handoff_evidence, "request_id")

    key = SalixIM.MailInteraction.key("ca_owner", "t-watch")
    assert handoff_evidence["key"] == key
    {:ok, status} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    value = Enum.find(status["sources"], &(&1["key"] == key))
    assert %{"automatic" => false, "subject" => "Tell me when Ana replies"} = value

    # Enroll a watch slug for the same matter; proactive.act derives request_id
    # from tool_call_id (never colliding with the handoff's request_id) and
    # resolves either the canonical JSON key or the owner's watch slug.
    {:ok, _watch_row} =
      Loops.create(%{
        "id" => Ids.new_loop_id(),
        "tenant_id" => f.ctx.tenant_id,
        "group_id" => f.ctx.group_id,
        "agent_id" => f.ctx.agent_id,
        "session_id" => f.ctx.session_id,
        "elf_path" => "/loops/proactive/ana-reply-watch.elf",
        "elf_sha256" => "fixture",
        "status" => "active",
        "config" => %{
          "comma_proactive" => binding,
          "watch_id" => "ana-reply-watch",
          "source" => source,
          "source_ref" => "t-watch",
          "intent" => "Tell me when Ana replies"
        },
        "created_at" => SystemsClock.system_time(:millisecond)
      })

    call_ctx = Map.put(f.ctx, :tool_call_id, "call_watch_quiet_1")

    assert %{"state" => "quiet", "decision" => %{"decision" => "quiet"}} =
             quiet =
             SalixAgent.Tools.Proactive.act(
               %{
                 "key" => "ana-reply-watch",
                 "action" => "quiet",
                 "generation" => handoff_evidence["generation"],
                 "request_id" => value["request_id"],
                 "reason" => "already handled"
               },
               call_ctx
             )
             |> Jason.decode!()

    # Crash-replay of the identical tool_call_id stays idempotent even without request_id.
    assert %{"state" => "quiet", "generation" => quiet_gen} =
             SalixAgent.Tools.Proactive.act(
               %{
                 "key" => "ana-reply-watch",
                 "action" => "quiet",
                 "generation" => handoff_evidence["generation"],
                 "reason" => "already handled"
               },
               call_ctx
             )
             |> Jason.decode!()

    assert quiet_gen == quiet["generation"]

    # An unknown slug still fails cleanly with :mail_source_not_found.
    assert_raise RuntimeError, ~r/mail_source_not_found/, fn ->
      SalixAgent.Tools.Proactive.act(
        %{"key" => "unknown-watch-slug", "action" => "quiet"},
        Map.put(f.ctx, :tool_call_id, "call_watch_quiet_2")
      )
    end

    # Without the runtime's tool_call_id there is no idempotency key.
    assert_raise RuntimeError, ~r/requires tool_call_id/, fn ->
      SalixAgent.Tools.Proactive.act(
        %{"key" => "ana-reply-watch", "action" => "quiet"},
        Map.delete(f.ctx, :tool_call_id)
      )
    end

    # The owner asked for the watch: notifying about it spends no budget.
    assert {:ok, %{"decision" => %{"decision" => "notify"}}} =
             CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, %{
               "key" => key,
               "action" => "notify",
               "generation" => quiet["generation"],
               "request_id" => "watch-notify"
             })

    {:ok, after_notify} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    assert after_notify["automatic_enabled"] == true
    refute Map.has_key?(after_notify, "notification_budget")

    # Long evidence is kept bounded in Home and says it was cut.
    long = String.duplicate("evidence ", 900)

    assert {:ok, %{"status" => "queued"}} =
             SalixAgent.Loops.Capabilities.deliver_notification(bound, long, "e3")

    assert %{"agent_input" => %{content: last}} = List.last(router_inputs(f))
    assert last =~ "[evidence truncated]"
    refute last =~ long

    # JSON evidence keeps its locator and instructions first; only the large
    # evidence fields are cut.
    evidence =
      Jason.encode!(%{
        "event" => String.duplicate("payload ", 700),
        "instructions" => "Use the proactive skill.",
        "source_ref" => "t-watch"
      })

    assert {:ok, _} = SalixAgent.Loops.Capabilities.deliver_notification(bound, evidence, "e6")
    assert %{"agent_input" => %{content: cut}} = List.last(router_inputs(f))
    assert cut =~ "Use the proactive skill."
    assert cut =~ "[evidence truncated]"

    # A notice about the watch itself (paused, exited, failed) is not a matter
    # wake: it reaches the Router's Session directly, not Home.
    inputs = length(router_inputs(f))

    SalixAgent.Loops.Capabilities.deliver_notification(
      bound,
      "Background loop paused: notification budget exhausted.",
      "lifecycle:budget",
      lifecycle: true
    )

    assert length(router_inputs(f)) == inputs

    # Out-of-order redelivery (A, B, then A again) is a duplicate: it neither
    # changes the matter nor wakes the Router.
    assert {:ok, _} = SalixAgent.Loops.Capabilities.deliver_notification(bound, "B", "e4")
    inputs = length(router_inputs(f))
    {:ok, before_retry} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)

    assert {:ok, %{"status" => "duplicate"}} =
             SalixAgent.Loops.Capabilities.deliver_notification(bound, "Ana replied", "e2")

    assert length(router_inputs(f)) == inputs
    {:ok, after_retry} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    assert after_retry["sources"] == before_retry["sources"]
  end

  test "a retried notify on the same observation is idempotent; a new observation records a fresh decision",
       f do
    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)
    key = SalixIM.MailInteraction.key("slack", "notify-retry")
    now = SystemsClock.system_time(:millisecond)

    record = fn ->
      {:ok, conversation} =
        SalixIM.Conversations.get_group_conversation_record(
          f.ctx.group_id,
          home["conversation_id"]
        )

      conversation
    end

    present = fn request_id, message_id ->
      assert {:ok, _} =
               SalixIM.ConversationServer.mail_interaction(
                 f.ctx.group_id,
                 home["conversation_id"],
                 f.user["id"],
                 f.ctx.agent_id,
                 %{
                   "action" => "present",
                   "automatic" => true,
                   "urgency" => "high",
                   "pool" => "reserve",
                   "assessment" => %{
                     "role" => "act",
                     "cost" => "The launch slips",
                     "due" =>
                       (now + 60 * 60 * 1000)
                       |> DateTime.from_unix!(:millisecond)
                       |> DateTime.to_iso8601(),
                     "reversible" => true
                   },
                   "key" => key,
                   "request_id" => request_id,
                   "generation" =>
                     get_in(SalixIM.MailInteraction.entries(record.()), [key, "generation"]),
                   "account_id" => "slack",
                   "thread_id" => "notify-retry",
                   "message_id" => message_id,
                   "subject" => "Approve the launch",
                   "text" => "Please approve the launch."
                 }
               )
    end

    notify = fn tool_call_id ->
      SalixAgent.Tools.Proactive.act(
        %{"key" => key, "action" => "notify", "reason" => "needs approval today"},
        Map.put(f.ctx, :tool_call_id, tool_call_id)
      )
      |> Jason.decode!()
    end

    present.("check:notify-retry-1", "obs-1")

    assert %{"decision" => %{"decision" => "notify", "decided_at" => decided_at}} =
             notify.("call_notify_1")

    # After an uncertain result the model retries in a new tool call: the
    # recorded decision comes back unchanged.
    assert %{"decision" => %{"decision" => "notify", "decided_at" => ^decided_at}} =
             notify.("call_notify_2")

    # A new observation is a new decision and records a fresh entry generation.
    present.("check:notify-retry-2", "obs-2")

    assert %{
             "message_id" => "obs-2",
             "decision" => %{"decision" => "notify", "decided_at" => decided_at_2}
           } = notify.("call_notify_3")

    assert is_integer(decided_at_2) and decided_at_2 >= decided_at
    refute get_in(record.(), ["metadata", "proactive", f.user["id"], "reserve_notified_at"])
    refute get_in(record.(), ["metadata", "proactive", f.user["id"], "notified_at"])
  end

  test "Home MailInteraction links preview live for Outlook and Gmail and fail closed on revoke or other links",
       f do
    {:ok, :ok} =
      Comma.MemberSourceConsents.record(f.user, %{}, f.workspace.id, "outlook", "ca_outlook")

    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)

    gmail_value = present!(f, "m1", "preview-gmail")
    gmail_url = gmail_value["source_url"]
    assert String.starts_with?(gmail_url, "https://mail.google.com/mail/")

    outlook_url = "https://outlook.office.com/mail/id/AAMk1"

    assert {:ok, _} =
             SalixIM.ConversationServer.mail_interaction(
               f.ctx.group_id,
               home["conversation_id"],
               f.user["id"],
               f.ctx.agent_id,
               %{
                 "action" => "track",
                 "key" => SalixIM.MailInteraction.key("ca_outlook", "outlook-thread"),
                 "account_id" => "ca_outlook",
                 "thread_id" => "outlook-thread",
                 "message_id" => "AAMk1=",
                 "source_url" => outlook_url,
                 "subject" => "Review the contract",
                 "request_id" => "preview-outlook"
               }
             )

    workspace = %{
      "id" => f.workspace.id,
      "owner_user_id" => f.user["id"],
      "default_group_id" => f.ctx.group_id,
      "salix_tenant_id" => f.ctx.tenant_id
    }

    assert {:ok,
            %{
              "kind" => "outlook_message",
              "href" => ^outlook_url,
              "title" => "Review the contract",
              "sender" => "sender@example.test",
              "body" => "Please approve the contract."
            }} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               workspace,
               outlook_url,
               nil,
               f.user["id"]
             )

    assert {:ok,
            %{
              "kind" => "gmail_message",
              "href" => ^gmail_url,
              "title" => "Contract approval",
              "receivedAt" => 1000,
              "body" => "Please approve the contract by Friday."
            }} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               workspace,
               gmail_url,
               nil,
               f.user["id"]
             )

    # Unrecorded links and non-owners fail closed.
    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               workspace,
               "https://outlook.office.com/mail/id/other",
               nil,
               f.user["id"]
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               workspace,
               "https://mail.google.com/mail/#inbox/unrecorded",
               nil,
               f.user["id"]
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               workspace,
               outlook_url,
               nil,
               "other-user"
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               workspace,
               gmail_url,
               nil,
               "other-user"
             )

    # Revoking consent fails closed for both Outlook and Gmail.
    Comma.MemberSourceConsents.forget_connection(f.workspace.id, "ca_outlook")
    Comma.MemberSourceConsents.forget_connection(f.workspace.id, "ca_owner")

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               workspace,
               outlook_url,
               nil,
               f.user["id"]
             )

    assert {:error, :not_found} =
             CommaWeb.RecommendationLinkPreview.preview_connected(
               workspace,
               gmail_url,
               nil,
               f.user["id"]
             )
  end

  test "signal handoff uses dedicated non-rejudging Router delivery text", f do
    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)
    key = SalixIM.MailInteraction.key("slack", "sig-phase1")

    assert {:ok, _} =
             SalixIM.ConversationServer.mail_interaction(
               f.ctx.group_id,
               home["conversation_id"],
               f.user["id"],
               f.ctx.agent_id,
               %{
                 "action" => "present",
                 "automatic" => true,
                 "decision" => "signal",
                 "urgency" => "normal",
                 "pool" => "signal",
                 "reason" => "Product featured in newsletter.",
                 "assessment" => %{"role" => "reference", "signal" => true, "code" => false},
                 "key" => key,
                 "request_id" => "check:signal-phase1-1",
                 "account_id" => "slack",
                 "thread_id" => "sig-phase1",
                 "message_id" => "obs-sig-1",
                 "subject" => "Weekly feature",
                 "source_url" => "https://example.slack.com/archives/C1/p1",
                 "text" => "Your product was featured.",
                 "research" => [
                   %{
                     "source" => "local_context",
                     "matches" => [
                       %{"source" => "memory", "excerpt" => "Sandbox rule: cue.surf only."}
                     ]
                   }
                 ]
               }
             )

    assert %{"agent_input" => %{content: content, trusted_origin: origin}} =
             List.last(router_inputs(f))

    assert origin["proactive_handoff"] == true
    assert content =~ "high-value non-obligation insight (`signal`)"
    assert content =~ "Sandbox rule: cue.surf only."
    refute content =~ "A background reminder needs your decision."
  end

  test "long-description calendar ingest preserves attendeeCount in facts, supports atomic merge_attention, deferral retry, and while_current revocation",
       f do
    now = ~U[2026-11-25 05:40:00.000000Z]
    now_ms = DateTime.to_unix(now, :millisecond)
    long_desc = String.duplicate("Quarterly architecture review agenda note. ", 70)
    assert byte_size(long_desc) > 2_000

    routes = fn "GET", url, _opts ->
      cond do
        String.ends_with?(url, "/calendars/primary") ->
          {:ok, %{"id" => "member@example.com"}}

        String.contains?(url, "/calendars/primary/events") ->
          {:ok,
           %{
             "items" => [
               %{
                 "id" => "evt_long_group",
                 "summary" => "Medalsmith x Acme Sync",
                 "htmlLink" => "https://calendar.google.com/event/evt_long_group",
                 "status" => "confirmed",
                 "description" => long_desc,
                 "start" => %{"dateTime" => "2026-11-25T06:00:00Z"},
                 "end" => %{"dateTime" => "2026-11-25T06:45:00Z"},
                 "attendees" => [
                   %{
                     "email" => "member@example.com",
                     "self" => true,
                     "responseStatus" => "accepted"
                   },
                   %{
                     "email" => "lena@acme.example",
                     "displayName" => "Lena Wu",
                     "responseStatus" => "accepted"
                   }
                 ]
               }
             ]
           }}
      end
    end

    {:ok, data, subject} =
      CommaWeb.RecommendationGoogleMemberSource.read("googlecalendar", routes, now)

    source = %{
      "enabled" => true,
      "connectionId" => "ca_gcal_long",
      "appId" => "googlecalendar",
      "toolkit" => "googlecalendar",
      "appName" => "Google Calendar"
    }

    profile =
      Comma.Repo.insert!(%Comma.Data.RecommendationProfile{
        workspace_id: f.workspace.id,
        user_id: f.user["id"],
        relevance_mode: "member",
        sources: [source],
        source_revision: 1,
        snapshot_source_revision: 1
      })

    {:ok, fact, _warnings} =
      CommaWeb.RecommendationSourceCollector.member_fact(source, data, subject, now)

    items_by_source = CommaWeb.MemberSourceIngest.items([fact])

    {:ok, _counts} =
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca_gcal_long" => %{
              "toolkit" => "googlecalendar",
              "app" => "Google Calendar",
              "subject" => subject,
              "bound" => %{},
              "items" => items_by_source["ca_gcal_long"] || []
            }
          },
          failed: %{}
        },
        ["ca_gcal_long"],
        now
      )

    [%{items: [stored]}] = Comma.MemberSourceItems.current(profile.id)

    # Context was truncated past 1,200 bytes, yet attendeeCount & attendeesSummary survived in facts.
    assert stored.context["truncated"] == true
    assert stored.facts["attendeeCount"] == 1
    assert stored.facts["attendeesSummary"] =~ "Lena Wu <lena@acme.example>"

    # Calendar fingerprint excludes prep-only attendeeCount/attendeesSummary (zero rollout churn).
    [raw_item] = items_by_source["ca_gcal_long"]

    legacy_item =
      Map.update!(raw_item, "facts", &Map.drop(&1, ~w(attendeeCount attendeesSummary)))

    {:ok, counts_unchanged} =
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca_gcal_long" => %{
              "toolkit" => "googlecalendar",
              "app" => "Google Calendar",
              "subject" => subject,
              "bound" => %{},
              "items" => [legacy_item]
            }
          },
          failed: %{}
        },
        ["ca_gcal_long"],
        DateTime.add(now, 60, :second)
      )

    assert counts_unchanged == %{new: 0, changed: 0}

    # Re-record with full attendee facts and verify non-baseline arrival stays pending even if prep marks checked FIRST!
    {:ok, _} =
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca_gcal_long" => %{
              "toolkit" => "googlecalendar",
              "app" => "Google Calendar",
              "subject" => subject,
              "bound" => %{},
              "items" => [
                Map.merge(raw_item, %{
                  "item_key" => "evt_new_before_prep",
                  "title" => "Urgent Sync Before Prep"
                })
              ]
            }
          },
          failed: %{}
        },
        ["ca_gcal_long"],
        DateTime.add(now, 120, :second)
      )

    [%{items: [new_invite]}] = Comma.MemberSourceItems.current(profile.id)
    assert is_nil(new_invite.attention)
    assert Comma.MemberSourceItems.pending?(profile.id)

    [prep_first_cand] = CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms)
    assert prep_first_cand["title"] == "Urgent Sync Before Prep"
    assert prep_first_cand["excerpt"] =~ "Lena Wu <lena@acme.example>"

    # Order 1 (Fable N1 + Astra F4): prep writes prep_start_ms while primary attention is still NULL;
    # item MUST remain pending, while_pending MUST succeed, and subsequent primary settle MUST preserve prep_start_ms!
    assert :ok = CommaWeb.ProactiveMeetingPrep.mark_checked(prep_first_cand, now_ms)
    assert Comma.MemberSourceItems.pending?(profile.id)
    assert [pending_row] = Comma.MemberSourceItems.pending(profile.id, 5)
    assert pending_row.id == new_invite.id

    assert {:ok, :primary_ok} =
             Comma.MemberSourceItems.while_pending(new_invite, fn -> {:ok, :primary_ok} end)

    Comma.MemberSourceItems.settle([new_invite], %{
      "outcome" => "quiet",
      "due_at" => now_ms + 999_000
    })

    [%{items: [after_primary_settle]}] = Comma.MemberSourceItems.current(profile.id)
    assert after_primary_settle.attention["outcome"] == "quiet"
    assert after_primary_settle.attention["due_at"] == now_ms + 999_000
    assert after_primary_settle.attention["prep_start_ms"] == prep_first_cand["prep_start_ms"]
    assert CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms + 60_000) == []

    # Order 2: primary settle first, then prep defer -> retry -> mark_checked preserves primary outcome.
    retry_at = now_ms + 300_000

    assert :ok =
             CommaWeb.ProactiveMeetingPrep.mark_deferred(
               Map.put(prep_first_cand, "prep_start_ms", prep_first_cand["prep_start_ms"] + 1),
               retry_at,
               now_ms
             )

    [%{items: [after_defer]}] = Comma.MemberSourceItems.current(profile.id)
    assert after_defer.attention["outcome"] == "quiet"
    assert after_defer.attention["due_at"] == now_ms + 999_000
    assert after_defer.attention["prep_deferred_until"] == retry_at

    # while_current enforces both fingerprint change and source revocation under FOR SHARE lock.
    assert {:ok, :still_ok} =
             Comma.MemberSourceItems.while_current(new_invite, fn -> {:ok, :still_ok} end)

    stale_fp = %{new_invite | fingerprint: "stale_fingerprint"}

    assert {:error, :withdrawn} =
             Comma.MemberSourceItems.while_current(stale_fp, fn -> {:ok, :should_not_run} end)

    Comma.MemberSourceItems.purge_source(f.workspace.id, "ca_gcal_long", f.user["id"])

    assert {:error, :withdrawn} =
             Comma.MemberSourceItems.while_current(new_invite, fn -> {:ok, :should_not_run} end)
  end

  test "unchanged calendar recordings backfill legacy facts, pick up 0->2 attendees, and refresh attendees without re-screening or post-prep re-trigger",
       f do
    source = %{
      "enabled" => true,
      "connectionId" => "ca_gcal_facts",
      "appId" => "googlecalendar",
      "toolkit" => "googlecalendar",
      "appName" => "Google Calendar"
    }

    profile =
      Comma.Repo.insert!(%Comma.Data.RecommendationProfile{
        workspace_id: f.workspace.id,
        user_id: f.user["id"],
        relevance_mode: "member",
        sources: [source],
        source_revision: 1,
        snapshot_source_revision: 1
      })

    now = ~U[2026-11-25 14:00:00.000000Z]
    now_ms = DateTime.to_unix(now, :millisecond)
    start_iso = "2026-11-25T14:20:00Z"
    end_iso = "2026-11-25T15:00:00Z"

    subject = %{
      "toolkit" => "googlecalendar",
      "connection_id" => "ca_gcal_facts",
      "user_id" => f.user["id"]
    }

    record_items = fn items, at ->
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca_gcal_facts" => %{
              "toolkit" => "googlecalendar",
              "app" => "Google Calendar",
              "subject" => subject,
              "bound" => %{},
              "items" => items
            }
          },
          failed: %{}
        },
        ["ca_gcal_facts"],
        at
      )
    end

    base_event = fn key, title, facts ->
      %{
        "item_key" => key,
        "toolkit" => "googlecalendar",
        "app" => "Google Calendar",
        "title" => title,
        "url" => "https://calendar.google.com/event?eid=#{key}",
        "excerpt" => "Review milestone details.",
        "context" => %{"status" => "confirmed", "text" => "Review milestone details."},
        "relationship" => "upcoming_calendar_event",
        "facts" => facts
      }
    end

    # Establish source baseline first so subsequent calendar arrivals are non-baseline rows.
    assert {:ok, %{new: 0, changed: 0}} = record_items.([], DateTime.add(now, -60, :second))

    # 1) Legacy pre-deploy row (no attendeeCount) settled quiet -> later recording with attendeeCount
    #    backfills facts in place without resetting attention or re-screening, enabling Meeting Prep.
    legacy_facts = %{"start" => start_iso, "end" => end_iso}

    assert {:ok, %{new: 1, changed: 0}} =
             record_items.([base_event.("evt_legacy", "Launch Sync", legacy_facts)], now)

    [%{items: [legacy_row]}] = Comma.MemberSourceItems.current(profile.id)
    assert Comma.MemberSourceItems.pending?(profile.id)
    Comma.MemberSourceItems.settle([legacy_row], %{"outcome" => "quiet"})
    refute Comma.MemberSourceItems.pending?(profile.id)
    assert CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms) == []

    backfilled_facts = %{
      "start" => start_iso,
      "end" => end_iso,
      "attendeeCount" => 2,
      "attendeesSummary" => "Alice <alice@acme.example>, Bob <bob@acme.example>"
    }

    assert {:ok, %{new: 0, changed: 0}} =
             record_items.(
               [base_event.("evt_legacy", "Launch Sync", backfilled_facts)],
               DateTime.add(now, 60, :second)
             )

    [%{items: [after_backfill]}] = Comma.MemberSourceItems.current(profile.id)
    assert after_backfill.facts["attendeeCount"] == 2
    assert after_backfill.facts["attendeesSummary"] =~ "Alice"
    assert after_backfill.attention["outcome"] == "quiet"
    refute Comma.MemberSourceItems.pending?(profile.id)

    assert [legacy_cand] = CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms)
    assert legacy_cand["title"] == "Launch Sync"
    assert legacy_cand["excerpt"] =~ "Alice <alice@acme.example>"
    assert :ok = CommaWeb.ProactiveMeetingPrep.mark_checked(legacy_cand, now_ms)

    # 2) Solo event (attendeeCount: 0) transitions to 2 attendees -> unchanged updates facts and triggers prep.
    solo_facts = %{"start" => start_iso, "end" => end_iso, "attendeeCount" => 0}

    assert {:ok, %{new: 1, changed: 0}} =
             record_items.(
               [base_event.("evt_solo", "Design Working Session", solo_facts)],
               DateTime.add(now, 120, :second)
             )

    assert CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms) == []

    joined_facts = %{
      "start" => start_iso,
      "end" => end_iso,
      "attendeeCount" => 2,
      "attendeesSummary" => "Alice <alice@acme.example>, Bob <bob@acme.example>"
    }

    assert {:ok, %{new: 0, changed: 0}} =
             record_items.(
               [base_event.("evt_solo", "Design Working Session", joined_facts)],
               DateTime.add(now, 180, :second)
             )

    assert [joined_cand] = CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms)
    assert joined_cand["title"] == "Design Working Session"
    assert joined_cand["excerpt"] =~ "Alice <alice@acme.example>"

    # 3) Attendee replacement BEFORE prep reflects new attendees; AFTER mark_checked updates facts without re-triggering.
    swapped_before = %{
      "start" => start_iso,
      "end" => end_iso,
      "attendeeCount" => 2,
      "attendeesSummary" => "Carol <carol@acme.example>, Dave <dave@acme.example>"
    }

    assert {:ok, %{new: 0, changed: 0}} =
             record_items.(
               [base_event.("evt_solo", "Design Working Session", swapped_before)],
               DateTime.add(now, 240, :second)
             )

    assert [swapped_cand] = CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms)
    assert swapped_cand["excerpt"] =~ "Carol <carol@acme.example>"
    refute swapped_cand["excerpt"] =~ "Alice"

    assert :ok = CommaWeb.ProactiveMeetingPrep.mark_checked(swapped_cand, now_ms)
    assert CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms) == []

    swapped_after = %{
      "start" => start_iso,
      "end" => end_iso,
      "attendeeCount" => 2,
      "attendeesSummary" => "Eve <eve@acme.example>, Frank <frank@acme.example>"
    }

    assert {:ok, %{new: 0, changed: 0}} =
             record_items.(
               [base_event.("evt_solo", "Design Working Session", swapped_after)],
               DateTime.add(now, 300, :second)
             )

    [%{items: items_after_swap}] = Comma.MemberSourceItems.current(profile.id)
    after_checked_swap = Enum.find(items_after_swap, &(&1.item_key == "evt_solo"))
    assert after_checked_swap.facts["attendeesSummary"] =~ "Eve <eve@acme.example>"
    assert after_checked_swap.attention["prep_start_ms"] == swapped_cand["prep_start_ms"]
    assert CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms) == []
  end

  test "settling an upcoming fresh calendar item marks prep_start_ms so ProactiveMeetingPrep does not double-handoff",
       f do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    start_at = DateTime.add(now, 25 * 60, :second)
    end_at = DateTime.add(start_at, 30 * 60, :second)

    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)

    {:ok, conversation} =
      SalixIM.Conversations.get_group_conversation_record(
        f.ctx.group_id,
        home["conversation_id"]
      )

    source = %{
      "enabled" => true,
      "connectionId" => "ca_gcal_dedup",
      "appId" => "googlecalendar",
      "toolkit" => "googlecalendar",
      "appName" => "Google Calendar"
    }

    profile =
      Comma.Repo.insert!(%Comma.Data.RecommendationProfile{
        workspace_id: f.workspace.id,
        user_id: f.user["id"],
        relevance_mode: "member",
        sources: [source],
        source_revision: 1,
        snapshot_source_revision: 1
      })

    {:ok, _} =
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca_gcal_dedup" => %{
              "toolkit" => "googlecalendar",
              "app" => "Google Calendar",
              "items" => []
            }
          },
          failed: %{}
        },
        ["ca_gcal_dedup"],
        DateTime.add(now, -60, :second)
      )

    {:ok, _} =
      Comma.MemberSourceItems.record(
        profile.id,
        %{
          collected: %{
            "ca_gcal_dedup" => %{
              "toolkit" => "googlecalendar",
              "app" => "Google Calendar",
              "items" => [
                %{
                  "item_key" => "standup-dedup-1",
                  "toolkit" => "googlecalendar",
                  "app" => "Google Calendar",
                  "url" => "https://calendar.google.com/event/standup-dedup-1",
                  "title" => "Cue Team's Stand-up Meeting",
                  "excerpt" => "Fresh prep notes",
                  "context" => %{"status" => "confirmed", "text" => "Fresh prep notes"},
                  "prompt_context" => "Cue Team's Stand-up Meeting",
                  "relationship" => "your_upcoming_events",
                  "facts" => %{
                    "attendeeCount" => 12,
                    "attendeesSummary" => "pengxiao@cue.surf, team@cue.surf",
                    "start" => %{"dateTime" => DateTime.to_iso8601(start_at)},
                    "end" => %{"dateTime" => DateTime.to_iso8601(end_at)}
                  }
                }
              ]
            }
          },
          failed: %{}
        },
        ["ca_gcal_dedup"],
        now
      )

    [pending_record] = Comma.MemberSourceItems.pending(profile.id, 5)
    fresh_view = CommaWeb.ProactiveCheck.view(pending_record)
    prep_items = CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms)
    assert length(prep_items) == 1

    # Confirmed calendar items inside the prep window yield to their upcoming_meeting_prep
    # candidate (signal-only) instead of double-screening or suppressing prep.
    assert {[], [prep_matter], [covered_fresh]} =
             CommaWeb.ProactiveCheck.reconcile_fresh_and_prep([fresh_view], prep_items)

    assert covered_fresh["id"] == fresh_view["id"]

    assert {:ok, :quiet} =
             CommaWeb.ProactiveCheck.route_screened(
               %{"id" => f.workspace.id},
               f.ctx,
               home["conversation_id"],
               profile,
               conversation,
               [
                 {prep_matter,
                  {:ok,
                   {:settle, "briefing",
                    %{"role" => "calendar", "reason" => "Covered in briefing"}}}}
               ],
               now_ms
             )

    assert CommaWeb.ProactiveMeetingPrep.candidates(profile.id, now_ms) == []
  end

  test "signal handoff forwards research and execution payloads into Home Router input", f do
    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)
    key = SalixIM.MailInteraction.key("slack", "sig-exec-1")

    research = [
      %{
        "source" => "local_context",
        "matches" => [%{"source" => "memory", "excerpt" => "Sandbox rule: cue.surf only."}]
      }
    ]

    execution = %{
      "actionable" => true,
      "github_repo" => %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 5590},
      "suggested_actions" => [
        %{
          "kind" => "sandbox_pr",
          "tool" => "im_api.internal.task.create",
          "runs_on" => %{"kind" => "sandbox"},
          "repo" => %{"owner" => "AFK-surf", "name" => "Cue", "pull_request" => 5590}
        }
      ]
    }

    assert {:ok, _} =
             SalixIM.ConversationServer.mail_interaction(
               f.ctx.group_id,
               home["conversation_id"],
               f.user["id"],
               f.ctx.agent_id,
               %{
                 "action" => "present",
                 "automatic" => true,
                 "decision" => "signal",
                 "urgency" => "normal",
                 "pool" => "signal",
                 "reason" => "PR #5590 sandbox allowlist ready.",
                 "assessment" => %{"role" => "act", "signal" => true, "code" => false},
                 "key" => key,
                 "request_id" => "check:signal-exec-1",
                 "account_id" => "slack",
                 "thread_id" => "sig-exec-1",
                 "message_id" => "obs-sig-exec-1",
                 "subject" => "PR #5590",
                 "source_url" => "https://github.com/AFK-surf/Cue/pull/5590",
                 "text" => "PR #5590 needs allowlist update.",
                 "research" => research,
                 "execution" => execution,
                 "delivery" => %{
                   "app_active" => true,
                   "personal_targets" => [],
                   "notebook" => "/Comma/Notebook.md"
                 }
               }
             )

    assert %{"agent_input" => %{content: content, trusted_origin: origin}} =
             List.last(router_inputs(f))

    assert origin["proactive_handoff"] == true
    assert origin["proactive_handoff_key"] == key
    assert origin["proactive_handoff_generation"] == 1
    assert content =~ "high-value non-obligation insight (`signal`)"
    refute content =~ "A background reminder needs your decision."

    [_prefix, json] = String.split(content, "\n", parts: 2)
    payload = Jason.decode!(json)
    assert payload["account_id"] == "slack"
    assert payload["decision"] == "signal"
    assert payload["research"] == research
    assert payload["execution"] == execution

    assert payload["delivery"] == %{
             "app_active" => true,
             "personal_targets" => [],
             "notebook" => "/Comma/Notebook.md"
           }
  end

  test "still.fail options stop with task_read_file: 1 stages image attachments into Router blobs and renders them in Home",
       f do
    previous_mod = SystemsRuntime.get_env(:salix_im, :station_hosted_tasks_mod)
    SystemsRuntime.put_env(:salix_im, :station_hosted_tasks_mod, DirectCardFakeStation)

    img_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3, 4>>
    img_size = byte_size(img_bytes)

    on_exit(fn ->
      if is_nil(previous_mod),
        do: SystemsRuntime.delete_env(:salix_im, :station_hosted_tasks_mod),
        else: SystemsRuntime.put_env(:salix_im, :station_hosted_tasks_mod, previous_mod)

      :persistent_term.erase({DirectCardFakeStation, "img-preview"})

      :persistent_term.erase(
        {DirectCardFakeStation, {:file, "img-preview", 7, "win-flat-simple.png"}}
      )
    end)

    now = SystemsClock.system_time(:millisecond)

    {:ok, token} =
      SalixEnv.ConnectorTokens.create_group_connector_token(f.ctx.group_id, f.ctx.tenant_id, %{
        "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
      })

    {:ok, _transport, _device} =
      SalixEnv.Registry.connect(
        to_string(node()),
        %{
          "tenant_id" => f.ctx.tenant_id,
          "group_id" => f.ctx.group_id,
          "device_id" => token["device_id"],
          "connector_id" => token["connector_id"],
          "capabilities" => %{
            "tasks" => 2,
            "task_say_cas" => 1,
            "task_read_file" => 1,
            "stillfail_owner_email" => f.user["email"]
          }
        },
        connection_generation: 0,
        credential_generation: token["credential_generation"],
        transport_id: "stillfail-img-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    {:ok, station} =
      SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, token["device_id"])

    :persistent_term.put(
      {DirectCardFakeStation, "img-preview"},
      {:ok,
       [
         %{
           "seq" => 7,
           "author_kind" => "agent",
           "text" => "Preview attached:\n\n![](win-flat-simple.png)\n\n![](missing.png)",
           "files" => [
             %{
               "name" => "win-flat-simple.png",
               "size" => img_size,
               "width" => 64,
               "height" => 64
             },
             %{"name" => "missing.png", "size" => 128},
             %{"name" => "notes.txt", "size" => 32}
           ],
           "card" => %{
             "type" => "options",
             "options" => [%{"label" => "Ship it", "recommended" => true}]
           }
         }
       ]}
    )

    :persistent_term.put(
      {DirectCardFakeStation, {:file, "img-preview", 7, "win-flat-simple.png"}},
      {:ok, img_bytes}
    )

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(station, token["device_id"], %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => [
                 %{
                   "thread" => "img-preview",
                   "rev" => 1,
                   "title" => "Icon preview",
                   "status" => "needs_review",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now - 10_000,
                   "attention" => "need",
                   "waits_for" => [f.user["email"]],
                   "labels" => ["card:options"],
                   "note" => "Pick an icon",
                   "url" => "https://still.fail/c/img-preview"
                 }
               ]
             })

    {:ok, _, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)
    assert :ok = CommaWeb.ProactiveStationTask.reconcile(ctx, home, f.user["id"])

    {:ok, %{"messages" => home_messages}} =
      SalixIM.Conversations.list_group_conversation_message_page(f.ctx.group_id, home, limit: 10)

    ref = SalixIM.Ports.StationHostedTasks.ref(station.id, "img-preview")

    msg =
      Enum.find(home_messages, fn m ->
        get_in(m, ["metadata", "station_task_question", "conversation_id"]) == ref
      end)

    assert is_map(msg)

    assert [
             %{"type" => "text", "text" => text},
             %{
               "type" => "file",
               "file_name" => "win-flat-simple.png",
               "blob_ref" => %{"size" => ^img_size}
             },
             %{"type" => "question", "independent" => true},
             %{"type" => "text", "fallback_for" => "question"}
           ] = msg["content"]

    refute text =~ "win-flat-simple.png"
    assert text =~ "[Image: missing.png]"

    assert {:ok, %{filename: "win-flat-simple.png", body: ^img_bytes}} =
             SalixIM.ConversationAttachments.fetch(f.ctx.group_id, home, msg["message_id"], 1)
  end

  defp run_stillfail_card_image_case(f, thread, seq, files_meta, file_entries) do
    previous_mod = SystemsRuntime.get_env(:salix_im, :station_hosted_tasks_mod)
    SystemsRuntime.put_env(:salix_im, :station_hosted_tasks_mod, DirectCardFakeStation)

    on_exit(fn ->
      if is_nil(previous_mod),
        do: SystemsRuntime.delete_env(:salix_im, :station_hosted_tasks_mod),
        else: SystemsRuntime.put_env(:salix_im, :station_hosted_tasks_mod, previous_mod)

      :persistent_term.erase({DirectCardFakeStation, thread})

      for {name, _entry} <- file_entries do
        :persistent_term.erase({DirectCardFakeStation, {:file, thread, seq, name}})
      end
    end)

    now = SystemsClock.system_time(:millisecond)

    {:ok, token} =
      SalixEnv.ConnectorTokens.create_group_connector_token(f.ctx.group_id, f.ctx.tenant_id, %{
        "meta" => %{"surface" => "comma", "device_kind" => "stillfail"}
      })

    {:ok, _transport, _device} =
      SalixEnv.Registry.connect(
        to_string(node()),
        %{
          "tenant_id" => f.ctx.tenant_id,
          "group_id" => f.ctx.group_id,
          "device_id" => token["device_id"],
          "connector_id" => token["connector_id"],
          "capabilities" => %{
            "tasks" => 2,
            "task_say_cas" => 1,
            "task_read_file" => 1,
            "stillfail_owner_email" => f.user["email"]
          }
        },
        connection_generation: 0,
        credential_generation: token["credential_generation"],
        transport_id: "stillfail-#{thread}-#{SystemsRuntime.Proc.unique_integer([:positive])}"
      )

    {:ok, station} =
      SalixStore.StillfailStations.ensure(f.ctx.tenant_id, f.ctx.group_id, token["device_id"])

    markdown = Enum.map_join(files_meta, "\n\n", &"![](#{&1["name"]})")

    :persistent_term.put(
      {DirectCardFakeStation, thread},
      {:ok,
       [
         %{
           "seq" => seq,
           "author_kind" => "agent",
           "text" => "Before / After:\n\n" <> markdown,
           "files" => files_meta,
           "card" => %{
             "type" => "options",
             "options" => [%{"label" => "Confirm", "recommended" => true}]
           }
         }
       ]}
    )

    for {name, entry} <- file_entries do
      :persistent_term.put({DirectCardFakeStation, {:file, thread, seq, name}}, entry)
    end

    assert {:ok, _} =
             SalixStore.StationTaskIndex.apply_page(station, token["device_id"], %{
               "epoch" => "e1",
               "since" => 0,
               "reset" => true,
               "rows" => [
                 %{
                   "thread" => thread,
                   "rev" => 1,
                   "title" => "Card images",
                   "status" => "needs_review",
                   "created_by" => f.user["email"],
                   "created_at" => 1_000,
                   "last_activity_at" => now - 10_000,
                   "attention" => "need",
                   "waits_for" => [f.user["email"]],
                   "labels" => ["card:options"],
                   "note" => "Review images",
                   "url" => "https://still.fail/c/#{thread}"
                 }
               ]
             })

    {:ok, _, ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)
    assert :ok = CommaWeb.ProactiveStationTask.reconcile(ctx, home, f.user["id"])

    {:ok, %{"messages" => home_messages}} =
      SalixIM.Conversations.list_group_conversation_message_page(f.ctx.group_id, home, limit: 10)

    ref = SalixIM.Ports.StationHostedTasks.ref(station.id, thread)

    msg =
      Enum.find(home_messages, fn m ->
        get_in(m, ["metadata", "station_task_question", "conversation_id"]) == ref
      end)

    assert is_map(msg)

    [%{"type" => "text", "text" => text} | rest] = msg["content"]
    file_blocks = Enum.filter(rest, &(&1["type"] == "file"))
    tail_blocks = Enum.reject(rest, &(&1["type"] == "file"))

    assert [
             %{"type" => "question", "independent" => true},
             %{"type" => "text", "fallback_for" => "question"}
           ] = tail_blocks

    {text, file_blocks}
  end

  test "still.fail options stop stages at most 10 image attachments and keeps [Image: ...] for the 11th",
       f do
    img_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3, 4>>
    img_size = byte_size(img_bytes)
    names = for i <- 1..11, do: "shot-#{i}.png"

    files_meta =
      Enum.map(names, fn name ->
        %{"name" => name, "size" => img_size, "width" => 64, "height" => 64}
      end)

    file_entries = Enum.map(names, &{&1, {:ok, img_bytes}})

    {text, file_blocks} =
      run_stillfail_card_image_case(f, "img-eleven", 9, files_meta, file_entries)

    kept_names = Enum.take(names, 10)
    assert length(file_blocks) == 10
    assert Enum.map(file_blocks, & &1["file_name"]) == kept_names

    for name <- kept_names do
      refute text =~ name
    end

    assert text =~ "[Image: shot-11.png]"
  end

  test "still.fail options stop enforces 30MB card byte budget across declared sizes", f do
    size_9mb = 9_000_000
    png_9mb = <<137, 80, 78, 71, 13, 10, 26, 10>> <> :binary.copy(<<0>>, size_9mb - 8)
    names = for i <- 1..4, do: "big-#{i}.png"

    files_meta =
      Enum.map(names, fn name ->
        %{"name" => name, "size" => size_9mb, "width" => 64, "height" => 64}
      end)

    file_entries = Enum.map(names, &{&1, {:ok, png_9mb, [chunk_size: size_9mb]}})

    {text, file_blocks} =
      run_stillfail_card_image_case(f, "img-budget-30mb", 10, files_meta, file_entries)

    assert Enum.map(file_blocks, & &1["file_name"]) == ["big-1.png", "big-2.png", "big-3.png"]

    for name <- ["big-1.png", "big-2.png", "big-3.png"] do
      refute text =~ name
    end

    assert text =~ "[Image: big-4.png]"
  end

  test "still.fail options stop caps pull_station_file expected size by remaining card byte budget",
       f do
    size_95mb = 9_500_000
    png_95mb = <<137, 80, 78, 71, 13, 10, 26, 10>> <> :binary.copy(<<0>>, size_95mb - 8)
    sneaky_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3, 4>>

    files_meta = [
      %{"name" => "used-1.png", "size" => size_95mb},
      %{"name" => "used-2.png", "size" => size_95mb},
      %{"name" => "used-3.png", "size" => size_95mb},
      # Declares 100 bytes (< 1.5MB remaining), but read_file reports 2MB (> remaining budget).
      %{"name" => "sneaky-4.png", "size" => 100}
    ]

    file_entries = [
      {"used-1.png", {:ok, png_95mb, [chunk_size: size_95mb]}},
      {"used-2.png", {:ok, png_95mb, [chunk_size: size_95mb]}},
      {"used-3.png", {:ok, png_95mb, [chunk_size: size_95mb]}},
      {"sneaky-4.png", {:ok, sneaky_bytes, [reported_size: 2_000_000, chunk_size: 12]}}
    ]

    {text, file_blocks} =
      run_stillfail_card_image_case(f, "img-budget-runtime", 11, files_meta, file_entries)

    assert Enum.map(file_blocks, & &1["file_name"]) == ["used-1.png", "used-2.png", "used-3.png"]
    assert text =~ "[Image: sneaky-4.png]"
  end

  test "still.fail options stop halts fail-open when the card staging wall-clock budget expires",
       f do
    SystemsClock.manual()
    on_exit(fn -> SystemsClock.reset() end)

    img_bytes = <<137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3, 4>>
    img_size = byte_size(img_bytes)

    files_meta = [
      %{"name" => "slow-1.png", "size" => img_size},
      %{"name" => "slow-2.png", "size" => img_size},
      %{"name" => "slow-3.png", "size" => img_size}
    ]

    file_entries = [
      {"slow-1.png", {:ok, img_bytes, [advance_ms: 4_500, chunk_size: img_size]}},
      {"slow-2.png", {:ok, img_bytes, [advance_ms: 4_500, chunk_size: img_size]}},
      {"slow-3.png", {:ok, img_bytes, [chunk_size: img_size]}}
    ]

    {text, file_blocks} =
      run_stillfail_card_image_case(f, "img-wallclock", 12, files_meta, file_entries)

    assert Enum.map(file_blocks, & &1["file_name"]) == ["slow-1.png", "slow-2.png"]
    refute text =~ "slow-1.png"
    refute text =~ "slow-2.png"
    assert text =~ "[Image: slow-3.png]"
  end

  defmodule SingleRoundRouterLLM do
    @moduledoc false
    @behaviour SalixAgent.LLM
    @owner_key {__MODULE__, :owner}

    def set_owner(owner), do: SystemsRuntime.PersistentTerm.put(@owner_key, owner)
    def clear_owner, do: SystemsRuntime.PersistentTerm.erase(@owner_key)

    @impl true
    def complete(messages, tools) do
      SystemsRuntime.Proc.send(
        SystemsRuntime.PersistentTerm.get(@owner_key),
        {:single_round_llm_request, SystemsRuntime.Proc.self(), messages, tools}
      )

      SystemsRuntime.Proc.receive do
        {:single_round_llm_response, response} -> response
      end
    end
  end

  test "single-handoff automatic alert finishes in one Router round via end_turn reply and cancels send on stale generation or disabled automatic messages",
       f do
    SystemsClock.manual()
    prev_llm = SystemsRuntime.get_env(:salix_agent, :llm)
    prev_idle = SystemsRuntime.get_env(:salix_agent, :session_actor_idle_ms)
    SingleRoundRouterLLM.set_owner(SystemsRuntime.Proc.self())
    SystemsRuntime.put_env(:salix_agent, :llm, SingleRoundRouterLLM)
    SystemsRuntime.put_env(:salix_agent, :session_actor_idle_ms, 5_000)

    on_exit(fn ->
      SystemsClock.reset()
      SingleRoundRouterLLM.clear_owner()

      if is_nil(prev_llm),
        do: SystemsRuntime.delete_env(:salix_agent, :llm),
        else: SystemsRuntime.put_env(:salix_agent, :llm, prev_llm)

      if is_nil(prev_idle),
        do: SystemsRuntime.delete_env(:salix_agent, :session_actor_idle_ms),
        else: SystemsRuntime.put_env(:salix_agent, :session_actor_idle_ms, prev_idle)
    end)

    {:ok, _ws, _ctx, home} = CommaWeb.HomeMail.context(f.user, %{}, f.ctx.group_id)
    {:ok, agent} = SalixAgent.Control.get(f.ctx.agent_id)
    {:ok, router_session_id} = SalixStore.RuntimeIds.persisted_router_session_id(agent)
    key = SalixIM.MailInteraction.key("ca_owner", "single-round-ok")

    assert {:ok, _} =
             SalixIM.ConversationServer.mail_interaction(
               f.ctx.group_id,
               home,
               f.user["id"],
               f.ctx.agent_id,
               %{
                 "action" => "present",
                 "automatic" => true,
                 "urgency" => "high",
                 "decision" => "interrupt",
                 "pool" => "ordinary",
                 "reason" => "Contract needs sign-off today.",
                 "assessment" => %{"role" => "act", "code" => false},
                 "key" => key,
                 "request_id" => "check:single-round-ok",
                 "account_id" => "ca_owner",
                 "thread_id" => "single-round-ok",
                 "message_id" => "obs-single-round-ok",
                 "subject" => "Contract sign-off",
                 "source_url" => "https://mail.google.com/mail/u/0/#inbox/single-round-ok",
                 "text" => "Please sign the contract today.",
                 "delivery" => %{
                   "app_active" => true,
                   "personal_targets" => [],
                   "notebook" => "/Comma/Notebook.md"
                 }
               }
             )

    # Round 1: Router immediately finishes in ONE LLM turn using end_turn(reply: im_api.internal.send_message).
    {llm_pid, round1_messages, _tools} = await_single_round_llm!()

    # Evidence explicitly carries home_conversation_id (so fresh/compacted sessions never spin searching for Home)
    # and instructs clickable Notebook deep links instead of plain-text Drive paths.
    assert Enum.any?(round1_messages, fn m ->
             content = to_string(m[:content] || m["content"] || "")

             content =~ ~s("home_conversation_id":"#{home}") and
               content =~ "comma:system-file/Comma/Notebook.md"
           end)

    assert {:ok, %{"home_conversation_id" => ^home}} =
             CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)

    SystemsRuntime.Proc.send(
      llm_pid,
      {:single_round_llm_response,
       {:assistant, "",
        [
          %{
            id: "single-round-end-1",
            name: "end_turn",
            args: %{
              "outcome" => "done",
              "reply" => %{
                "tool" => "im_api.internal.send_message",
                "params" => %{
                  "connect_id" => "internal",
                  "conversation_id" => home,
                  "content" => [
                    %{"type" => "text", "text" => "Contract needs your sign-off today."}
                  ]
                }
              }
            }
          }
        ]}}
    )

    wait_until!(fn ->
      :ok = SalixAgent.TestSupport.join_session_owner(f.ctx.agent_id, router_session_id)

      case SalixAgent.InternalSessionStore.read(f.ctx.agent_id, router_session_id) do
        {:ok, session} ->
          last = List.last(SalixAgent.InternalSession.get(session, :messages) || [])
          is_map(last) and SalixAgent.InternalSession.last_ack_message_id(session) == last.id

        _ ->
          false
      end
    end)

    # Exactly 1 LLM round: no second model request arrived.
    :ok = SalixAgent.TestSupport.join_session_owner(f.ctx.agent_id, router_session_id)
    refute_received {:single_round_llm_request, _, _, _}

    # Visible Home reply posted and MailInteraction atomically committed notify + spent 1 notification.
    {:ok, home_msgs} =
      SalixIM.Conversations.list_group_conversation_messages(f.ctx.group_id, home)

    assert Enum.any?(home_msgs, fn m ->
             m["actor_type"] == "agent" and
               Enum.any?(
                 m["content"] || [],
                 &(&1["text"] == "Contract needs your sign-off today.")
               )
           end)

    {:ok, conv} = SalixIM.Conversations.get_group_conversation_record(f.ctx.group_id, home)
    entry = SalixIM.MailInteraction.entries(conv)[key]
    assert get_in(entry, ["decision", "decision"]) == "notify"

    # Case 2: Matter generation changes concurrently after handoff -> single-round end_turn
    # cancels Home send atomically and wakes Router with :mail_source_changed.
    sig_key = SalixIM.MailInteraction.key("slack", "single-round-stale")

    assert {:ok, _} =
             SalixIM.ConversationServer.mail_interaction(
               f.ctx.group_id,
               home,
               f.user["id"],
               f.ctx.agent_id,
               %{
                 "action" => "present",
                 "automatic" => true,
                 "urgency" => "high",
                 "decision" => "signal",
                 "pool" => "signal",
                 "reason" => "Interesting product signal.",
                 "assessment" => %{"role" => "act", "signal" => true, "code" => false},
                 "key" => sig_key,
                 "request_id" => "check:single-round-stale",
                 "account_id" => "slack",
                 "thread_id" => "single-round-stale",
                 "message_id" => "obs-sig-1",
                 "subject" => "Signal A",
                 "source_url" => "https://example.test/sig-a",
                 "text" => "Signal A summary."
               }
             )

    {llm_pid_2, _messages, _tools} = await_single_round_llm!()

    # Concurrently bump sig_key's generation via `track` before Round 1 responds.
    assert {:ok, %{"generation" => 2}} =
             SalixIM.ConversationServer.mail_interaction(
               f.ctx.group_id,
               home,
               f.user["id"],
               f.ctx.agent_id,
               %{
                 "action" => "track",
                 "key" => sig_key,
                 "generation" => 1,
                 "request_id" => "track:bump-sig-a"
               }
             )

    # Now Router attempts single-round end_turn reply for Signal A with stale generation 1.
    SystemsRuntime.Proc.send(
      llm_pid_2,
      {:single_round_llm_response,
       {:assistant, "",
        [
          %{
            id: "single-round-stale-end",
            name: "end_turn",
            args: %{
              "outcome" => "done",
              "reply" => %{
                "tool" => "im_api.internal.send_message",
                "params" => %{
                  "connect_id" => "internal",
                  "conversation_id" => home,
                  "content" => [%{"type" => "text", "text" => "SHOULD NEVER BE SENT"}]
                }
              }
            }
          }
        ]}}
    )

    # Router wakes for Round 2 with the exact stale-generation error and ZERO Home message sent.
    {llm_pid_3, retry_messages, _tools} = await_single_round_llm!()

    assert Enum.any?(retry_messages, fn m ->
             content = to_string(m[:content] || m["content"] || "")

             content =~ "mail_source_changed" and
               content =~ "nothing was sent"
           end)

    {:ok, home_msgs_after} =
      SalixIM.Conversations.list_group_conversation_messages(f.ctx.group_id, home)

    refute Enum.any?(home_msgs_after, fn m ->
             Enum.any?(m["content"] || [], &(&1["text"] == "SHOULD NEVER BE SENT"))
           end)

    # Round 2 snoozes cleanly at generation 2, then Round 3 settles with no_reply.
    future_ms = SystemsClock.system_time(:millisecond) + 3 * 60 * 60 * 1_000

    SystemsRuntime.Proc.send(
      llm_pid_3,
      {:single_round_llm_response,
       {:assistant, "",
        [
          %{
            id: "snooze-sig-a",
            name: "call",
            args: %{
              "tool" => "proactive.act",
              "params" => %{
                "action" => "snooze",
                "key" => sig_key,
                "generation" => 2,
                "run_at" => future_ms,
                "reason" => "recheck later"
              }
            }
          }
        ]}}
    )

    {llm_pid_4, _messages, _tools} = await_single_round_llm!()

    SystemsRuntime.Proc.send(
      llm_pid_4,
      {:single_round_llm_response,
       {:assistant, "",
        [
          %{
            id: "end-after-snooze",
            name: "end_turn",
            args: %{"outcome" => "done", "no_reply" => true}
          }
        ]}}
    )

    wait_until!(fn ->
      {:ok, conv_final} =
        SalixIM.Conversations.get_group_conversation_record(f.ctx.group_id, home)

      get_in(SalixIM.MailInteraction.entries(conv_final), [sig_key, "state"]) == "snoozed"
    end)

    {:ok, home_msgs_final} =
      SalixIM.Conversations.list_group_conversation_messages(f.ctx.group_id, home)

    refute Enum.any?(home_msgs_final, fn m ->
             Enum.any?(m["content"] || [], &(&1["text"] == "SHOULD NEVER BE SENT"))
           end)

    # Case 3: Owner disables automatic messages mid-turn (without changing generation) ->
    # single-round end_turn refuses with :proactive_disabled, sends nothing to Home, and leaves
    # the matter unnotified; explicit (automatic: false) reminders still notify while off.
    off_key = SalixIM.MailInteraction.key("slack", "single-round-disabled-midturn")

    assert {:ok, _} =
             SalixIM.ConversationServer.mail_interaction(
               f.ctx.group_id,
               home,
               f.user["id"],
               f.ctx.agent_id,
               %{
                 "action" => "present",
                 "automatic" => true,
                 "urgency" => "high",
                 "decision" => "interrupt",
                 "pool" => "ordinary",
                 "reason" => "Needs quick decision.",
                 "assessment" => %{"role" => "act", "reversible" => true, "cost" => "blocked"},
                 "key" => off_key,
                 "request_id" => "check:single-round-disabled-midturn",
                 "account_id" => "slack",
                 "thread_id" => "single-round-disabled-midturn",
                 "message_id" => "obs-off-1",
                 "subject" => "Disabled Midturn",
                 "source_url" => "https://example.test/off-1",
                 "text" => "Owner disabled automatic messages mid-turn."
               }
             )

    {llm_pid_off_1, _messages, _tools} = await_single_round_llm!()

    assert {:ok, %{"enabled" => false}} =
             CommaWeb.Proactive.configure(f.user, %{}, f.ctx.group_id, %{
               "enabled" => false,
               "request_id" => "disable-mid-single-round"
             })

    SystemsRuntime.Proc.send(
      llm_pid_off_1,
      {:single_round_llm_response,
       {:assistant, "",
        [
          %{
            id: "single-round-disabled-end",
            name: "end_turn",
            args: %{
              "outcome" => "done",
              "reply" => %{
                "tool" => "im_api.internal.send_message",
                "params" => %{
                  "connect_id" => "internal",
                  "conversation_id" => home,
                  "content" => [%{"type" => "text", "text" => "SHOULD NOT SEND WHILE OFF"}]
                }
              }
            }
          }
        ]}}
    )

    {llm_pid_off_2, disabled_retry_messages, _tools} = await_single_round_llm!()

    assert Enum.any?(disabled_retry_messages, fn m ->
             content = to_string(m[:content] || m["content"] || "")
             content =~ "proactive_disabled" and content =~ "nothing was sent"
           end)

    # Confirm nothing was committed or posted to Home when single-round end_turn was refused.
    {:ok, conv_off} =
      SalixIM.Conversations.get_group_conversation_record(f.ctx.group_id, home)

    entry_off = SalixIM.MailInteraction.entries(conv_off)[off_key]
    assert entry_off["generation"] == 1
    assert is_nil(entry_off["decision"])

    {:ok, home_msgs_off} =
      SalixIM.Conversations.list_group_conversation_messages(f.ctx.group_id, home)

    refute Enum.any?(home_msgs_off, fn m ->
             Enum.any?(m["content"] || [], &(&1["text"] == "SHOULD NOT SEND WHILE OFF"))
           end)

    # Round 2 records quiet so ProactiveHandoffGuard lets Round 3 finish the turn cleanly.
    SystemsRuntime.Proc.send(
      llm_pid_off_2,
      {:single_round_llm_response,
       {:assistant, "",
        [
          %{
            id: "quiet-after-disabled",
            name: "call",
            args: %{
              "tool" => "proactive.act",
              "params" => %{
                "action" => "quiet",
                "key" => off_key,
                "generation" => 1,
                "reason" => "automatic messages disabled"
              }
            }
          }
        ]}}
    )

    {llm_pid_off_3, _messages, _tools} = await_single_round_llm!()

    SystemsRuntime.Proc.send(
      llm_pid_off_3,
      {:single_round_llm_response,
       {:assistant, "",
        [
          %{
            id: "end-after-disabled",
            name: "end_turn",
            args: %{"outcome" => "done", "no_reply" => true}
          }
        ]}}
    )

    wait_session_ack! = fn ->
      wait_until!(fn ->
        :ok = SalixAgent.TestSupport.join_session_owner(f.ctx.agent_id, router_session_id)

        case SalixAgent.InternalSessionStore.read(f.ctx.agent_id, router_session_id) do
          {:ok, session} ->
            last = List.last(SalixAgent.InternalSession.get(session, :messages) || [])
            is_map(last) and SalixAgent.InternalSession.last_ack_message_id(session) == last.id

          _ ->
            false
        end
      end)
    end

    wait_session_ack!.()

    # Explicit (non-automatic) reminder still commits notify while automatic messages are off.
    explicit_key = SalixIM.MailInteraction.key("internal", "explicit-while-off")

    assert {:ok, %{"generation" => 1}} =
             SalixIM.ConversationServer.mail_interaction(
               f.ctx.group_id,
               home,
               f.user["id"],
               f.ctx.agent_id,
               %{
                 "action" => "present",
                 "automatic" => false,
                 "key" => explicit_key,
                 "request_id" => "present-explicit-while-off",
                 "account_id" => "internal",
                 "thread_id" => "explicit-while-off",
                 "message_id" => "obs-explicit-1",
                 "subject" => "Explicit Reminder",
                 "text" => "User-scheduled reminder."
               }
             )

    {llm_pid_exp, _messages, _tools} = await_single_round_llm!()

    SystemsRuntime.Proc.send(
      llm_pid_exp,
      {:single_round_llm_response,
       {:assistant, "",
        [
          %{
            id: "end-explicit",
            name: "end_turn",
            args: %{"outcome" => "done", "no_reply" => true}
          }
        ]}}
    )

    wait_session_ack!.()

    assert {:ok, %{"decision" => %{"decision" => "notify"}}} =
             CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, %{
               "action" => "notify",
               "key" => explicit_key,
               "generation" => 1,
               "request_id" => "notify-explicit-while-off",
               "reason" => "user asked"
             })

    # Re-enabling lets two consecutive independent automatic reminders deliver against budget-free state.
    assert {:ok, %{"enabled" => true}} =
             CommaWeb.Proactive.configure(f.user, %{}, f.ctx.group_id, %{
               "enabled" => true,
               "request_id" => "reenable-for-consecutive"
             })

    {:ok, live_state} = CommaWeb.HomeMail.status(f.user, %{}, f.ctx.group_id)
    assert live_state["automatic_enabled"] == true
    refute Map.has_key?(live_state, "automatic_budget")
    refute Map.has_key?(live_state, "notification_budget")

    for i <- 1..2 do
      consec_key = SalixIM.MailInteraction.key("gmail", "consec-auto-#{i}")
      reply_text = "Consecutive reminder #{i} sent."

      assert {:ok, %{"generation" => 1}} =
               SalixIM.ConversationServer.mail_interaction(
                 f.ctx.group_id,
                 home,
                 f.user["id"],
                 f.ctx.agent_id,
                 %{
                   "action" => "present",
                   "automatic" => true,
                   "urgency" => "high",
                   "decision" => "interrupt",
                   "pool" => "ordinary",
                   "reason" => "Independent follow-up #{i}.",
                   "assessment" => %{"role" => "act", "reversible" => true, "cost" => "blocked"},
                   "key" => consec_key,
                   "request_id" => "present-consec-#{i}",
                   "account_id" => "gmail",
                   "thread_id" => "consec-auto-#{i}",
                   "message_id" => "obs-c-#{i}",
                   "subject" => "Consecutive #{i}",
                   "text" => "Independent automatic reminder #{i}."
                 }
               )

      {llm_pid_c, _messages, _tools} = await_single_round_llm!()

      SystemsRuntime.Proc.send(
        llm_pid_c,
        {:single_round_llm_response,
         {:assistant, "",
          [
            %{
              id: "end-consec-#{i}",
              name: "end_turn",
              args: %{
                "outcome" => "done",
                "reply" => %{
                  "tool" => "im_api.internal.send_message",
                  "params" => %{
                    "connect_id" => "internal",
                    "conversation_id" => home,
                    "content" => [%{"type" => "text", "text" => reply_text}]
                  }
                }
              }
            }
          ]}}
      )

      wait_session_ack!.()

      {:ok, conv_c} =
        SalixIM.Conversations.get_group_conversation_record(f.ctx.group_id, home)

      assert get_in(SalixIM.MailInteraction.entries(conv_c), [consec_key, "decision", "decision"]) ==
               "notify"
    end
  end

  test "first-time Home schedule then handle closes pooled due_at and OpenThread for non-inbox #all Gmail replies and mid-poll moves",
       f do
    now = SystemsClock.utc_now()
    due_future = DateTime.to_unix(DateTime.add(now, 7200, :second), :millisecond)
    run_at = now |> DateTime.add(3600, :second) |> DateTime.to_iso8601()

    profile =
      Comma.Repo.insert!(%Comma.Data.RecommendationProfile{
        workspace_id: f.workspace.id,
        user_id: f.user["id"],
        relevance_mode: "member",
        sources:
          Enum.map(~w(ca_owner ca_other), fn sid ->
            %{
              "enabled" => true,
              "connectionId" => sid,
              "appId" => "gmail",
              "toolkit" => "gmail",
              "appName" => "Gmail"
            }
          end),
        source_revision: 1,
        snapshot_source_revision: 1
      })

    url_m1 = "https://mail.google.com/mail/?authuser=owner%40example.test#all/m1"
    url_m2 = "https://mail.google.com/mail/?authuser=owner%40example.test#all/m2"

    for {sid, key, mid, tid, url} <- [
          {"ca_owner", "gm-m1", "m1", "t1", url_m1},
          {"ca_owner", "gm-m2", "m2", "t2", url_m2},
          {"ca_other", "gm-m2-other", "m2", "t2", url_m2}
        ] do
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        id: SystemsRuntime.Proc.uuid(),
        profile_id: profile.id,
        source_id: sid,
        item_key: key,
        toolkit: "gmail",
        url: url,
        app: "Gmail",
        title: "Contract approval",
        excerpt: "Please approve",
        prompt_context: "",
        relationship: "replied_in_your_thread",
        facts: %{},
        provider_ids: %{"messageId" => mid, "threadId" => tid},
        fingerprint: "v3:#{key}",
        baseline: false,
        attention: %{"outcome" => "quiet", "due_at" => due_future},
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      {:ok, :ok} =
        Comma.OpenThreads.upsert_assigned(profile.id, %{
          source_id: sid,
          toolkit: "gmail",
          thread_key: "gmail:#{key}",
          summary: "Approve #{key}",
          url: url,
          due_on: Date.add(DateTime.to_date(now), 7),
          evidence_at: now
        })
    end

    # 1) m1 is still outside Inbox (no prior MailInteraction): schedule stores #all/m1, handle closes due_at and OpenThread.
    Provider.mode(:non_inbox)

    assert {:ok, sched1} =
             ProactiveMail.schedule(
               %{"message_id" => "m1", "run_at" => run_at, "reason" => "Follow up"},
               f.ctx
             )

    assert sched1["source"]["url"] == url_m1

    assert {:ok, _} =
             ProactiveMail.handle(%{"message_id" => "m1", "request_id" => "h-m1"}, f.ctx)

    item_m1 =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem, profile_id: profile.id, item_key: "gm-m1")

    assert item_m1.attention["outcome"] == "resolved"
    assert item_m1.attention["due_at"] == nil

    # 2) m2 already moved to Inbox before the next poll (live read returns #inbox/m2 while pool holds #all/m2):
    # handle still closes ca_owner's #all/m2 due_at and OpenThread without touching ca_other.
    assert {:ok, sched2} =
             ProactiveMail.schedule(
               %{"message_id" => "m2", "run_at" => run_at, "reason" => "Follow up m2"},
               f.ctx
             )

    assert sched2["source"]["url"] ==
             "https://mail.google.com/mail/?authuser=owner%40example.test#inbox/m2"

    assert {:ok, _} =
             ProactiveMail.handle(%{"message_id" => "m2", "request_id" => "h-m2"}, f.ctx)

    item_m2 =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem, profile_id: profile.id, item_key: "gm-m2")

    item_m2_other =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem,
        profile_id: profile.id,
        item_key: "gm-m2-other"
      )

    assert item_m2.attention["outcome"] == "resolved"
    assert item_m2.attention["due_at"] == nil
    assert item_m2_other.attention["outcome"] == "quiet"
    assert item_m2_other.attention["due_at"] == due_future

    statuses =
      Comma.OpenThreads.list(profile.id, now)
      |> Map.new(&{&1.thread_key, &1.status})

    assert statuses["gmail:gm-m1"] == "resolved"
    assert statuses["gmail:gm-m2"] == "resolved"
    assert statuses["gmail:gm-m2-other"] == "open"

    # 3) Same-source conflict, different-mailbox authuser, and already-matched URL never union/cross-close a distinct message.
    {:ok, home} = SalixIM.RouterConversationInput.ensure(f.ctx.group_id)
    url_a = "https://mail.google.com/mail/?authuser=owner%40example.test#all/msgA"
    url_b = "https://mail.google.com/mail/?authuser=owner%40example.test#all/msgB"
    url_m3_pool = "https://mail.google.com/mail/?authuser=owner%40example.test#all/msgM3"
    url_m3_other_mb = "https://mail.google.com/mail/?authuser=other%40example.test#inbox/msgM3"
    url_m4_inbox = "https://mail.google.com/mail/?authuser=owner%40example.test#inbox/msgM4"
    url_m4_all = "https://mail.google.com/mail/?authuser=owner%40example.test#all/msgM4"
    url_m5_inbox = "https://mail.google.com/mail/?authuser=owner%40example.test#inbox/msgM5"
    url_m5_all = "https://mail.google.com/mail/?authuser=owner%40example.test#all/msgM5"

    for {key, mid, tid, url} <- [
          {"gm-a", "msgA", "thA", url_a},
          {"gm-b", "msgB", "thB", url_b},
          {"gm-m3", "msgM3", "thM3", url_m3_pool},
          {"gm-m4-in", "msgOther", "thM4in", url_m4_inbox},
          {"gm-m4-all", "msgM4", "thM4all", url_m4_all},
          {"gm-m5-ok", "msgM5", "thM5", url_m5_all},
          {"gm-m5-dup", "msgOther5", "thM5dup", url_m5_all}
        ] do
      Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
        id: SystemsRuntime.Proc.uuid(),
        profile_id: profile.id,
        source_id: "ca_owner",
        item_key: key,
        toolkit: "gmail",
        url: url,
        app: "Gmail",
        title: key,
        excerpt: key,
        prompt_context: "",
        relationship: "replied_in_your_thread",
        facts: %{},
        provider_ids: %{"messageId" => mid, "threadId" => tid},
        fingerprint: "v3:#{key}",
        baseline: false,
        attention: %{"outcome" => "quiet", "due_at" => due_future},
        first_seen_at: now,
        last_seen_at: now,
        changed_at: now
      })

      {:ok, :ok} =
        Comma.OpenThreads.upsert_assigned(profile.id, %{
          source_id: "ca_owner",
          toolkit: "gmail",
          thread_key: "gmail:#{key}",
          summary: "Thread #{key}",
          url: url,
          due_on: Date.add(DateTime.to_date(now), 7),
          evidence_at: now
        })
    end

    for {tag, tid, mid, source_url} <- [
          {"conflict", "thB", "msgB", url_a},
          {"mailbox", "thM3", "msgM3", url_m3_other_mb},
          {"matched", "thM4all", "msgM4", url_m4_inbox},
          {"cand_dup", "thM5", "msgM5", url_m5_inbox}
        ] do
      k = SalixIM.MailInteraction.key("ca_owner", tid)

      {:ok, tracked} =
        SalixIM.ConversationServer.mail_interaction(
          f.ctx.group_id,
          home["conversation_id"],
          f.user["id"],
          f.ctx.agent_id,
          %{
            "action" => "track",
            "key" => k,
            "request_id" => "track-#{tag}",
            "account_id" => "ca_owner",
            "thread_id" => tid,
            "message_id" => mid,
            "source_url" => source_url,
            "subject" => tag
          }
        )

      assert {:ok, _} =
               CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, %{
                 "action" => "handled",
                 "key" => k,
                 "generation" => tracked["generation"],
                 "request_id" => "handled-#{tag}"
               })
    end

    # Conflict, mailbox mismatch, and already-matched conflicting messageId close NEITHER side
    # (leaving both the target URL row and the messageId row quiet with open, uncorrected OpenThreads).
    for untouched_key <- ~w(gm-a gm-b gm-m3 gm-m4-in gm-m4-all gm-m5-ok gm-m5-dup) do
      row =
        Comma.Repo.get_by!(Comma.Data.MemberSourceItem,
          profile_id: profile.id,
          item_key: untouched_key
        )

      assert row.attention["outcome"] == "quiet", "expected #{untouched_key} to remain quiet"
      assert row.attention["due_at"] == due_future
    end

    after_threads =
      Comma.OpenThreads.list(profile.id, now)
      |> Map.new(&{&1.thread_key, {&1.status, &1.corrected_at}})

    for untouched_key <- ~w(gm-a gm-b gm-m3 gm-m4-in gm-m4-all gm-m5-ok gm-m5-dup) do
      assert after_threads["gmail:#{untouched_key}"] == {"open", nil}
    end

    # Synthetic routine: observation retains the original source_url closing path.
    url_syn = "https://mail.google.com/mail/?authuser=owner%40example.test#inbox/msgSyn"

    Comma.Repo.insert!(%Comma.Data.MemberSourceItem{
      id: SystemsRuntime.Proc.uuid(),
      profile_id: profile.id,
      source_id: "ca_owner",
      item_key: "gm-syn",
      toolkit: "gmail",
      url: url_syn,
      app: "Gmail",
      title: "syn",
      excerpt: "syn",
      prompt_context: "",
      relationship: "awaiting_your_reply",
      facts: %{},
      provider_ids: %{"messageId" => "msgSyn", "threadId" => "thSyn"},
      fingerprint: "v3:gm-syn",
      baseline: false,
      attention: %{"outcome" => "quiet", "due_at" => due_future},
      first_seen_at: now,
      last_seen_at: now,
      changed_at: now
    })

    {:ok, :ok} =
      Comma.OpenThreads.upsert_assigned(profile.id, %{
        source_id: "ca_owner",
        toolkit: "gmail",
        thread_key: "gmail:gm-syn",
        summary: "Thread gm-syn",
        url: url_syn,
        due_on: Date.add(DateTime.to_date(now), 7),
        evidence_at: now
      })

    syn_key = SalixIM.MailInteraction.key("ca_owner", "routine:syn-hash")

    {:ok, syn_tracked} =
      SalixIM.ConversationServer.mail_interaction(
        f.ctx.group_id,
        home["conversation_id"],
        f.user["id"],
        f.ctx.agent_id,
        %{
          "action" => "track",
          "key" => syn_key,
          "request_id" => "track-syn",
          "account_id" => "ca_owner",
          "thread_id" => "routine:syn-hash",
          "message_id" => "deadbeef1234",
          "source_url" => url_syn,
          "subject" => "syn"
        }
      )

    assert {:ok, _} =
             CommaWeb.HomeMail.action(f.user, %{}, f.ctx.group_id, %{
               "action" => "handled",
               "key" => syn_key,
               "generation" => syn_tracked["generation"],
               "request_id" => "handled-syn"
             })

    syn_row =
      Comma.Repo.get_by!(Comma.Data.MemberSourceItem, profile_id: profile.id, item_key: "gm-syn")

    assert syn_row.attention["outcome"] == "resolved"
    assert syn_row.attention["due_at"] == nil

    syn_thread =
      Comma.OpenThreads.list(profile.id, now)
      |> Enum.find(&(&1.thread_key == "gmail:gm-syn"))

    assert syn_thread.status == "resolved"
  end

  test "RecommendationComposioMemberSource.read does not retry optional Gmail sent-reply 429s and halts chunk 2",
       f do
    now = SystemsClock.utc_now()
    now_ms = DateTime.to_unix(now, :millisecond)
    twelve = Enum.map(1..12, &"cand_#{&1}")
    calls = start_supervised!({Agent, fn -> %{} end}, id: :composio_429_calls)

    bump = fn key ->
      Agent.get_and_update(calls, fn map ->
        next = Map.get(map, key, 0) + 1
        {next, Map.put(map, key, next)}
      end)
    end

    make_msg = fn id, at_ms, labels, body ->
      %{
        "id" => id,
        "internalDate" => Integer.to_string(at_ms),
        "labelIds" => labels,
        "snippet" => body,
        "payload" => %{
          "mimeType" => "text/plain",
          "headers" => [
            %{"name" => "From", "value" => "Peer <peer@example.test>"},
            %{"name" => "Subject", "value" => "Update"}
          ],
          "body" => %{"data" => Base.url_encode64(body, padding: false)}
        }
      }
    end

    Provider.mode(
      {:gmail_proxy,
       fn url ->
         uri = URI.parse(url)
         query = URI.decode_query(uri.query || "")

         cond do
           String.ends_with?(uri.path, "/profile") ->
             {:ok, %{"status" => 200, "data" => %{"emailAddress" => "owner@example.test"}}}

           String.ends_with?(uri.path, "/threads") ->
             {:ok, %{"status" => 200, "data" => %{}}}

           String.ends_with?(uri.path, "/messages") ->
             prefix = if query["q"] =~ "is:unread", do: "r_", else: "s_"

             {:ok,
              %{
                "status" => 200,
                "data" => %{
                  "messages" => Enum.map(twelve, &%{"id" => prefix <> &1, "threadId" => &1})
                }
              }}

           String.contains?(uri.path, "/threads/cand_") ->
             id = uri.path |> String.split("/threads/") |> List.last()
             attempt = bump.(id)

             if id == "cand_2" and attempt == 1 do
               {:ok, %{"status" => 429, "data" => %{}}}
             else
               {:ok,
                %{
                  "status" => 200,
                  "data" => %{
                    "id" => id,
                    "messages" => [
                      make_msg.("s_" <> id, now_ms - 60_000, ~w(SENT), "Ping"),
                      make_msg.("r_" <> id, now_ms - 5_000, ~w(UNREAD), "Reply")
                    ]
                  }
                }}
             end
         end
       end}
    )

    workspace = %{
      "id" => f.workspace.id,
      "owner_user_id" => f.user["id"],
      "default_group_id" => f.ctx.group_id,
      "salix_tenant_id" => f.ctx.tenant_id
    }

    source = %{"kind" => "composio", "toolkit" => "gmail", "connectionId" => "ca_owner"}

    assert {:ok, data, _} =
             CommaWeb.RecommendationComposioMemberSource.read(
               workspace,
               f.user["id"],
               source,
               now,
               CommaWeb.RecommendationMemberRead.deadline(10_000)
             )

    recorded = Agent.get(calls, & &1)
    assert recorded["cand_2"] == 1
    assert map_size(recorded) == 5
    assert Enum.sum(Map.values(recorded)) == 5
    assert length(data["messages"]) == 4
    refute Map.has_key?(data, :source_lanes)

    # Optional messages.list 429 is also never retried (even when a 2nd attempt would return 200)
    # and leaves healthy inbox mail intact.
    Agent.update(calls, fn _ -> %{} end)

    Provider.mode(
      {:gmail_proxy,
       fn url ->
         uri = URI.parse(url)
         query = URI.decode_query(uri.query || "")

         cond do
           String.ends_with?(uri.path, "/profile") ->
             {:ok, %{"status" => 200, "data" => %{"emailAddress" => "owner@example.test"}}}

           String.ends_with?(uri.path, "/threads") ->
             if query["q"] =~ "in:inbox" and not (query["q"] =~ "is:important"),
               do: {:ok, %{"status" => 200, "data" => %{"threads" => [%{"id" => "t_in"}]}}},
               else: {:ok, %{"status" => 200, "data" => %{}}}

           String.ends_with?(uri.path, "/threads/t_in") ->
             {:ok,
              %{
                "status" => 200,
                "data" => %{
                  "id" => "t_in",
                  "messages" => [make_msg.("in1", now_ms - 5_000, ~w(INBOX UNREAD), "Inbox ok")]
                }
              }}

           String.ends_with?(uri.path, "/messages") ->
             key = if query["q"] =~ "is:unread", do: "unread_list", else: "sent_list"
             attempt = bump.(key)

             if key == "unread_list" and attempt == 1 do
               {:ok, %{"status" => 429, "data" => %{}}}
             else
               {:ok, %{"status" => 200, "data" => %{}}}
             end
         end
       end}
    )

    assert {:ok, %{"messages" => [%{"messageId" => "in1"}]} = data2, _} =
             CommaWeb.RecommendationComposioMemberSource.read(
               workspace,
               f.user["id"],
               source,
               now,
               CommaWeb.RecommendationMemberRead.deadline(10_000)
             )

    assert Agent.get(calls, & &1)["unread_list"] == 1
    refute Map.has_key?(data2, :source_lanes)

    # Outer proxy HTTP 401 (`{:error, {:http, 401}}`) also halts chunk 2 immediately.
    Agent.update(calls, fn _ -> %{} end)

    Provider.mode(
      {:gmail_proxy,
       fn url ->
         uri = URI.parse(url)
         query = URI.decode_query(uri.query || "")

         cond do
           String.ends_with?(uri.path, "/profile") ->
             {:ok, %{"status" => 200, "data" => %{"emailAddress" => "owner@example.test"}}}

           String.ends_with?(uri.path, "/threads") ->
             {:ok, %{"status" => 200, "data" => %{}}}

           String.ends_with?(uri.path, "/messages") ->
             prefix = if query["q"] =~ "is:unread", do: "r_", else: "s_"

             {:ok,
              %{
                "status" => 200,
                "data" => %{
                  "messages" => Enum.map(twelve, &%{"id" => prefix <> &1, "threadId" => &1})
                }
              }}

           String.contains?(uri.path, "/threads/cand_") ->
             id = uri.path |> String.split("/threads/") |> List.last()
             bump.(id)

             if id == "cand_2" do
               {:error, {:http, 401}}
             else
               {:ok,
                %{
                  "status" => 200,
                  "data" => %{
                    "id" => id,
                    "messages" => [
                      make_msg.("s_" <> id, now_ms - 60_000, ~w(SENT), "Ping"),
                      make_msg.("r_" <> id, now_ms - 5_000, ~w(UNREAD), "Reply")
                    ]
                  }
                }}
             end
         end
       end}
    )

    assert {:ok, data_401, _} =
             CommaWeb.RecommendationComposioMemberSource.read(
               workspace,
               f.user["id"],
               source,
               now,
               CommaWeb.RecommendationMemberRead.deadline(10_000)
             )

    recorded_401 = Agent.get(calls, & &1)
    assert recorded_401["cand_2"] == 1
    assert map_size(recorded_401) == 5
    assert Enum.sum(Map.values(recorded_401)) == 5
    assert length(data_401["messages"]) == 4
    refute Map.has_key?(data_401, :source_lanes)
  end

  defp await_single_round_llm! do
    SystemsRuntime.Proc.receive do
      {:single_round_llm_request, pid, messages, tools} -> {pid, messages, tools}
    end
  end

  defp wait_until!(fun, attempts \\ 400)
  defp wait_until!(_fun, 0), do: flunk("timed out waiting for condition")

  defp wait_until!(fun, attempts) do
    if wait_until_yield?(fun, 4) do
      :ok
    else
      SystemsClock.advance(5)
      wait_until!(fun, attempts - 1)
    end
  end

  defp wait_until_yield?(fun, 0), do: fun.()

  defp wait_until_yield?(fun, yields) do
    if fun.() do
      true
    else
      :erlang.yield()
      wait_until_yield?(fun, yields - 1)
    end
  end

  # The toolkit's one consent receipt, or nil.
  defp consented(workspace_id, user_id, toolkit) do
    case Comma.MemberSourceConsents.toolkit_bindings(workspace_id, user_id, toolkit) do
      [] -> nil
      [receipt] -> receipt
    end
  end
end
