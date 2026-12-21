defmodule CommaWeb.ProactiveCrossStoreConcurrencyTest do
  @moduledoc """
  Real multi-connection PostgreSQL concurrency barrier tests for the PG<->Home
  cross-store commit boundary (`I0` unified `RecommendationProfile -> Draft`
  lock order). Uses `CommaWeb.TestRepoSandbox.start_owner!(:multi_connection)`
  so concurrent tasks hold independent PG connections and genuinely block on
  `SELECT ... FOR UPDATE`, verified via `pg_locks` with zero sleeps.
  """
  use SystemsClock.Case, async: false

  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]

  alias Comma.Data.{
    EphemeralProactiveDraft,
    RecommendationProfile,
    Workspace,
    WorkspaceMembership
  }

  alias Comma.{MemberSourceItems, ProactiveDrafts, Repo}
  alias CommaWeb.ProactiveTr.Home
  alias SalixIM.{ConversationServer, MailInteraction}
  alias SalixStore.Ids

  @t0 1_796_910_000_000

  setup do
    owner = CommaWeb.TestRepoSandbox.start_owner!(:multi_connection)

    old =
      for {app, key} <- [
            {:salix_store, :s3_backend},
            {:salix_agent, :group_context_mod},
            {:comma_web, :proactive_tr_ports},
            {:comma_core, :proactivity_enabled},
            {:comma_core, :proactivity_user_ids}
          ],
          do: {app, key, SystemsRuntime.get_env(app, key)}

    on_exit(fn ->
      Enum.each(old, fn {app, key, value} ->
        if is_nil(value),
          do: SystemsRuntime.delete_env(app, key),
          else: SystemsRuntime.put_env(app, key, value)
      end)

      CommaWeb.TestRepoSandbox.stop_owner(owner)
    end)

    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)

    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    SalixAgent.TestSupport.configure_control_fixtures!()

    tenant = SalixAgent.TestSupport.new_tenant_id()
    group = Ids.new_group_id(tenant)

    router =
      SalixAgent.TestSupport.create_control_agent!(Ids.new_agent_id(group), %{
        "tenant_id" => tenant,
        "group_id" => group,
        "role" => "router"
      })

    SalixAgent.TestSupport.create_control_group!(group, %{"router_agent_id" => router["agent_id"]})

    uniq = SystemsRuntime.Proc.unique_integer([:positive])
    {:ok, user} = Comma.Accounts.create_user(%{"email" => "cstore-#{uniq}@comma.test"})
    {:ok, session} = Comma.Accounts.create_session(user["id"])

    SystemsRuntime.put_env(:comma_core, :proactivity_enabled, false)
    SystemsRuntime.put_env(:comma_core, :proactivity_user_ids, [user["id"]])

    workspace =
      Repo.insert!(%Workspace{
        id: "wsp-cstore-#{uniq}",
        owner_user_id: user["id"],
        salix_tenant_id: tenant,
        salix_group_id: group,
        group_generation: "generation-1",
        salix_router_agent_id: router["agent_id"],
        salix_worker_agent_id: Ids.new_agent_id(group),
        billing_owner_id: "billing-cstore-#{uniq}",
        name: "CrossStore",
        status: "active"
      })

    %WorkspaceMembership{}
    |> WorkspaceMembership.changeset(%{
      workspace_id: workspace.id,
      user_id: user["id"],
      role: "owner",
      status: "active"
    })
    |> Repo.insert!()

    {:ok, loaded} = CommaWeb.ProactiveTr.load(user, session, workspace.id)
    home_id = loaded.home

    profile =
      %RecommendationProfile{}
      |> RecommendationProfile.create_changeset(%{
        workspace_id: workspace.id,
        user_id: user["id"],
        relevance_mode: "member",
        timezone: "Asia/Singapore"
      })
      |> Repo.insert!()
      |> Ecto.Changeset.change(
        sources: [
          %{
            "connectionId" => "ca_slack",
            "appId" => "slack",
            "kind" => "managed_oauth",
            "enabled" => true
          },
          %{
            "connectionId" => "ca_github",
            "appId" => "github",
            "kind" => "managed_oauth",
            "enabled" => true
          }
        ]
      )
      |> Repo.update!()

    SystemsRuntime.put_env(:comma_web, :proactive_tr_ports, %{
      now_ms: fn -> @t0 end,
      schedule_reap: fn _, _, _ -> :ok end,
      sources: %{
        grants: fn _ws, _uid, _prof ->
          %{
            "slack" => %{
              source: "ca_slack",
              toolkit: "slack",
              subject: "slack:acme:" <> user["id"]
            },
            "github" => %{
              source: "ca_github",
              toolkit: "github",
              subject: "github:acme:" <> user["id"]
            }
          }
        end
      }
    })

    on_exit(fn ->
      Repo.delete_all(from(d in EphemeralProactiveDraft, where: d.workspace_id == ^workspace.id))
      Repo.delete_all(from(p in RecommendationProfile, where: p.workspace_id == ^workspace.id))
    end)

    {:ok,
     user: user,
     session: session,
     workspace: workspace,
     profile: profile,
     group: group,
     home: home_id}
  end

  defp current_backend_pid! do
    %{rows: [[pid]]} = Repo.query!("SELECT pg_backend_pid()")
    pid
  end

  defp wait_for_pg_lock_waiter!(holder_pid, query_pattern \\ "%comma_recommendation_profiles%") do
    sql = """
    SELECT count(*)
    FROM pg_stat_activity a
    WHERE $1 = ANY(pg_blocking_pids(a.pid))
      AND a.query ILIKE $2
    """

    result =
      Enum.reduce_while(1..50_000, :timeout, fn _, _ ->
        case Repo.query(sql, [holder_pid, query_pattern]) do
          {:ok, %{rows: [[count]]}} when is_integer(count) and count > 0 ->
            {:halt, :ok}

          _ ->
            :erlang.yield()
            {:cont, :timeout}
        end
      end)

    assert result == :ok,
           "timed out waiting for PG waiter blocked on holder pid #{holder_pid} matching #{query_pattern}"
  end

  defp observe!(ctx, root_key, extra \\ %{}) do
    mail_key = MailInteraction.tr_key(root_key)

    {:ok, val} =
      ConversationServer.mail_tr(
        ctx.group,
        ctx.home,
        ctx.user["id"],
        Map.merge(
          %{
            "action" => "tr_observe",
            "key" => mail_key,
            "root_key" => root_key,
            "anchor" => "slack:acme/C0CONC0001/1796900000.000100",
            "title" => "Concurrency test",
            "evidence_rev" => "ev1:conc"
          },
          extra
        )
      )

    {mail_key, val}
  end

  defp put_attrs(ctx, root_key, mail_key, epoch, extra \\ %{}) do
    Map.merge(
      %{
        profile_id: ctx.profile.id,
        owner_user_id: ctx.user["id"],
        workspace_id: ctx.workspace.id,
        root_key: root_key,
        mail_key: mail_key,
        intent_epoch: epoch,
        evidence_rev: "ev1:conc",
        title: "Concurrent Draft",
        contributing_sources: [
          %{
            "source_id" => "ca_slack",
            "toolkit" => "slack",
            "anchor_key" => "slack:acme/C0CONC0001/1796900000.000100"
          },
          %{
            "source_id" => "ca_github",
            "toolkit" => "github",
            "anchor_key" => "github:acme/repo/issues/1"
          }
        ],
        body_markdown: "# Concurrent PRD\n",
        artifact_kind: "prd"
      },
      extra
    )
  end

  test "R2-C-b I0: ProactiveDrafts.put concurrent with Home.dismiss serializes without deadlock or mis-burn",
       ctx do
    root_key = "rk1:conc_put_dismiss"
    {mail_key, val1} = observe!(ctx, root_key)
    epoch1 = val1["message_id"]
    now = DateTime.from_unix!(@t0 * 1000, :microsecond)

    # Dismiss epoch 1 and reopen to epoch 2
    {:ok, _} =
      ConversationServer.mail_tr(ctx.group, ctx.home, ctx.user["id"], %{
        "action" => "tr_dismiss",
        "key" => mail_key,
        "intent_epoch" => epoch1
      })

    {^mail_key, val2} = observe!(ctx, root_key, %{"reopen" => true})
    epoch2 = val2["message_id"]
    assert epoch2 != epoch1

    parent = self()

    # Connection 1: ProactiveDrafts.put holds Profile -> Draft lock while committing epoch 2
    put_task =
      Task.async(fn ->
        ProactiveDrafts.put(put_attrs(ctx, root_key, mail_key, epoch2), now, fn handle ->
          send(parent, {:put_holding, self(), current_backend_pid!()})

          receive do
            :release_put -> :ok
          end

          {:ok, _} =
            ConversationServer.mail_tr(ctx.group, ctx.home, ctx.user["id"], %{
              "action" => "tr_draft",
              "key" => mail_key,
              "intent_epoch" => epoch2,
              "draft_id" => handle.draft_id,
              "draft_rev" => handle.draft_rev,
              "evidence_rev" => "ev1:conc"
            })

          :ok
        end)
      end)

    {put_pid, put_pg_pid} =
      receive do
        {:put_holding, pid, pg_pid} -> {pid, pg_pid}
      end

    # Connection 2: stale Home.dismiss for epoch 1 blocks on real PG Profile FOR UPDATE
    dismiss_task =
      Task.async(fn ->
        Home.dismiss(ctx.user, ctx.session, mail_key, %{
          "workspace_id" => ctx.workspace.id,
          "intent_epoch" => epoch1
        })
      end)

    wait_for_pg_lock_waiter!(put_pg_pid)
    send(put_pid, :release_put)

    assert {:ok, row2} = Task.await(put_task, :infinity)
    assert {:ok, %{ok: true}} = Task.await(dismiss_task, :infinity)

    # Epoch 2 draft must still be readable (not burned by stale epoch 1 dismiss!)
    assert {:ok, _} =
             ProactiveDrafts.get_readable(row2.id, ctx.user["id"], ctx.workspace.id, now)
  end

  test "R2-C-b I0: ProactiveDrafts.put, with_locked (accept_r/save_ack), and MemberSourceItems.purge_source serialize with zero deadlock",
       ctx do
    {:ok, c, ports} = CommaWeb.ProactiveTr.Drafts.context(ctx.user, ctx.session, ctx.workspace.id)
    {:ok, scope} = CommaWeb.ProactiveTr.Drafts.scope(c, ports)

    {:ok, anchor} =
      Comma.ProactiveRootIdentity.anchor("slack", "slack:acme/C0CONC0001/1796900000.000100")

    {:ok, root} = CommaWeb.ProactiveTr.Drafts.root_for(scope, anchor)
    root_key = root.root_key
    {mail_key, val} = observe!(ctx, root_key)
    epoch = val["message_id"]
    now = DateTime.from_unix!(@t0 * 1000, :microsecond)
    parent = self()

    # (a) put holds Profile -> Draft lock while purge_source blocks on Profile FOR UPDATE
    put_task =
      Task.async(fn ->
        ProactiveDrafts.put(put_attrs(ctx, root_key, mail_key, epoch), now, fn handle ->
          send(parent, {:put_lock, self(), current_backend_pid!()})

          receive do
            :release_put -> :ok
          end

          {:ok, _} =
            ConversationServer.mail_tr(ctx.group, ctx.home, ctx.user["id"], %{
              "action" => "tr_draft",
              "key" => mail_key,
              "intent_epoch" => epoch,
              "draft_id" => handle.draft_id,
              "draft_rev" => handle.draft_rev,
              "evidence_rev" => "ev1:conc"
            })

          :ok
        end)
      end)

    {put_pid, put_pg_pid} =
      receive do
        {:put_lock, pid, pg_pid} -> {pid, pg_pid}
      end

    purge_task =
      Task.async(fn ->
        MemberSourceItems.purge_source(ctx.workspace.id, "ca_github", ctx.user["id"])
      end)

    wait_for_pg_lock_waiter!(put_pg_pid)
    send(put_pid, :release_put)

    assert {:ok, _row} = Task.await(put_task, :infinity)
    assert :ok = Task.await(purge_task, :infinity)

    # Purge ran immediately after put committed -> 0 drafts survive
    refute ProactiveDrafts.for_root(ctx.workspace.id, ctx.user["id"], root_key)

    # (b) Re-insert draft, then with_locked (accept_r / save_ack lock path) concurrent with purge_source
    {^mail_key, val2} = observe!(ctx, root_key, %{"draft_gone" => true, "reopen" => true})
    epoch2 = val2["message_id"]

    {:ok, row2} =
      ProactiveDrafts.put(put_attrs(ctx, root_key, mail_key, epoch2), now, fn handle ->
        {:ok, _} =
          ConversationServer.mail_tr(ctx.group, ctx.home, ctx.user["id"], %{
            "action" => "tr_draft",
            "key" => mail_key,
            "intent_epoch" => epoch2,
            "draft_id" => handle.draft_id,
            "draft_rev" => handle.draft_rev,
            "evidence_rev" => "ev1:conc"
          })

        :ok
      end)

    # Hold Profile -> Draft lock via with_locked, spawn purge_source on conn 2 -> blocks on Profile FOR UPDATE
    lock_task =
      Task.async(fn ->
        ProactiveDrafts.with_locked(row2.id, ctx.user["id"], ctx.workspace.id, 1, now, fn row ->
          send(parent, {:with_locked_held, self(), current_backend_pid!()})

          receive do
            :release_with_locked -> :ok
          end

          {:ok, row.id}
        end)
      end)

    {lock_pid, lock_pg_pid} =
      receive do
        {:with_locked_held, pid, pg_pid} -> {pid, pg_pid}
      end

    purge_task2 =
      Task.async(fn ->
        MemberSourceItems.purge_source(ctx.workspace.id, "ca_github", ctx.user["id"])
      end)

    wait_for_pg_lock_waiter!(lock_pg_pid)
    send(lock_pid, :release_with_locked)

    assert {:ok, id} = Task.await(lock_task, :infinity)
    assert id == row2.id
    assert :ok = Task.await(purge_task2, :infinity)

    # After purge_source completes, row2 is deleted and save_ack/accept_r cannot revive or accept it
    refute ProactiveDrafts.for_root(ctx.workspace.id, ctx.user["id"], root_key)

    assert {:error, :draft_unavailable} =
             Home.apply(
               ctx.user,
               ctx.session,
               mail_key,
               %{
                 "workspace_id" => ctx.workspace.id,
                 "mode" => "save_local_ack",
                 "lane" => "R",
                 "intent_epoch" => epoch2,
                 "draft_id" => row2.id,
                 "draft_rev" => 1,
                 "burn_after_save" => true
               },
               []
             )
  end

  test "R2-C-b P1-5: with_locked, with_root_locked, and put all block on RecommendationProfile FOR UPDATE before touching Draft",
       ctx do
    root_key = "rk1:conc_profile_first"
    {mail_key, val} = observe!(ctx, root_key)
    epoch = val["message_id"]
    now = DateTime.from_unix!(@t0 * 1000, :microsecond)

    {:ok, row} =
      ProactiveDrafts.put(put_attrs(ctx, root_key, mail_key, epoch), now, fn _handle -> :ok end)

    parent = self()

    # Verify each of the 3 lock entry points blocks specifically on a connection holding ONLY RecommendationProfile FOR UPDATE
    for {label, run_waiter} <- [
          {:with_locked,
           fn ->
             ProactiveDrafts.with_locked(row.id, ctx.user["id"], ctx.workspace.id, 1, now, fn r ->
               {:ok, r.id}
             end)
           end},
          {:with_root_locked,
           fn ->
             ProactiveDrafts.with_root_locked(ctx.user["id"], ctx.workspace.id, root_key, fn r ->
               {:ok, r && r.id}
             end)
           end},
          {:put,
           fn ->
             ProactiveDrafts.put(
               put_attrs(ctx, root_key, mail_key, epoch, %{
                 draft_id: row.id,
                 expected_rev: 1,
                 body_markdown: "# Updated under profile lock\n"
               }),
               now,
               fn _handle -> :ok end
             )
           end}
        ] do
      holder_task =
        Task.async(fn ->
          Repo.transaction(fn ->
            Repo.one!(
              from(p in RecommendationProfile,
                where: p.id == ^ctx.profile.id,
                lock: "FOR UPDATE"
              )
            )

            send(parent, {:profile_only_held, label, self(), current_backend_pid!()})

            receive do
              :release_profile -> :ok
            end
          end)
        end)

      {holder_pid, holder_pg_pid} =
        receive do
          {:profile_only_held, ^label, pid, pg_pid} -> {pid, pg_pid}
        end

      waiter_task = Task.async(run_waiter)

      wait_for_pg_lock_waiter!(holder_pg_pid, "%comma_recommendation_profiles%")
      send(holder_pid, :release_profile)

      assert {:ok, :ok} = Task.await(holder_task, :infinity)
      assert {:ok, _} = Task.await(waiter_task, :infinity)
    end
  end
end
