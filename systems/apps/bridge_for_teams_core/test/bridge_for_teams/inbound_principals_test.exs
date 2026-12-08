defmodule BridgeForTeams.InboundPrincipalsTest do
  @moduledoc """
  CFT's projection of who leads an Agent Swarm and who owns its Organization
  onto the Swarm's Feishu and Lark connects (`BridgeForTeams.InboundPrincipals`),
  and the rule for work sent to a Swarm whose inbound whitelist is on.

  A membership write enqueues a sync in its own transaction; the sync builds
  the lists again from the memberships as they are when it runs. The Salix
  seam is scripted: the directory maps emails to open_ids, and each Group
  write is what crossed it.
  """
  use BridgeForTeams.DataCase, async: false

  import Ecto.Query

  alias BridgeForTeams.{Accounts, InboundPrincipals, Memberships, Orgs, Projects, Repo}
  alias BridgeForTeams.Salix.Reconciler
  alias BridgeForTeams.Schema.ReconcileOutbox

  defmodule Client do
    @moduledoc false

    def create_tenant(_attrs), do: {:ok, %{}}
    def get_tenant_config(_tenant_id, _name, default), do: {:ok, default}
    def update_tenant_config(_tenant_id, _name, value), do: {:ok, value}

    # One Feishu, one Lark and one Slack connect: only the first two take keys.
    def memory_writers_overview(_tenant_id, group_id) do
      stored = Process.get({:group, group_id}, %{})

      {:ok,
       %{
         "connects" => [
           %{"connect_id" => "imc_f", "provider" => "feishu"},
           %{"connect_id" => "imc_l", "provider" => "lark"},
           %{"connect_id" => "imc_s", "provider" => "slack"}
         ],
         "lead_principals" => stored["lead_principals"] || [],
         "department_principals" => stored["department_principals"] || [],
         "inbound_sync" => stored["inbound_sync"],
         "inbound_whitelist" =>
           stored["inbound_whitelist"] || %{"restricted" => false, "members" => []}
       }}
    end

    def data_policy_department_members(_tenant_id, _group_id, connect_id, rules) do
      cond do
        connect_id in Process.get(:dept_broken, []) ->
          {:error, :directory_incomplete}

        true ->
          table = Process.get(:dept_members, %{})

          open_ids =
            rules
            |> Enum.flat_map(&Map.get(table, {connect_id, &1["department_id"]}, []))
            |> Enum.uniq()

          {:ok, open_ids}
      end
    end

    # The directory: an email names one open_id per connect, a missing email
    # nobody, `:fail` a read that failed on every connect, and a connect id
    # in `:broken` a connect whose every read fails.
    def data_policy_people(_tenant_id, _group_id, connect_id, email) do
      cond do
        connect_id in Process.get(:broken, []) -> {:error, :directory_incomplete}
        connect_id in Process.get(:unreadable, []) -> {:error, {:connect_unavailable, :s3}}
        true -> person(Map.get(Process.get(:directory, %{}), email), connect_id, email)
      end
    end

    defp person(nil, _connect_id, _email), do: {:ok, []}
    defp person(:fail, _connect_id, _email), do: {:error, :directory_incomplete}

    defp person(open_id, connect_id, email),
      do: {:ok, [%{"id" => "#{open_id}_#{connect_id}", "email" => email}]}

    # `:on_write`, once, is a membership write that lands while the run is
    # between its read and its write: a concurrent run's newer answer.
    def update_group(group_id, _tenant_id, attrs) do
      with fun when is_function(fun, 0) <- Process.delete(:on_write), do: fun.()
      SystemsRuntime.Proc.send(SystemsRuntime.Proc.self(), {:update_group, group_id, attrs})
      Process.put({:group, group_id}, Map.merge(Process.get({:group, group_id}, %{}), attrs))
      {:ok, %{}}
    end

    def get_group(group_id), do: Process.get({:get_group, group_id}, {:ok, %{}})
  end

  setup do
    previous = SystemsRuntime.get_env(:bridge_for_teams_core, :salix_client)
    SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, Client)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:bridge_for_teams_core, :salix_client, previous),
        else: SystemsRuntime.delete_env(:bridge_for_teams_core, :salix_client)
    end)

    {:ok, org} = Orgs.create_org(%{name: "Acme", slug: "acme-#{uniq()}"})
    owner = user!("owner")
    {:ok, _} = Memberships.put_org_member(org.id, owner.id, "owner")
    %{org: org, owner: owner}
  end

  defp uniq, do: SystemsRuntime.Proc.unique_integer([:positive])

  defp user!(name) do
    {:ok, user} = Accounts.create_user(%{email: "#{name}-#{uniq()}@acme.test", name: name})
    Process.put(:directory, Map.put(Process.get(:directory, %{}), user.email, "ou_#{name}"))
    user
  end

  defp sync_rows(project_id) do
    from(r in ReconcileOutbox,
      where:
        r.aggregate == "project" and r.aggregate_id == ^project_id and
          r.op == "sync_inbound_principals" and r.status == "pending"
    )
    |> Repo.aggregate(:count)
  end

  # The reconciler applies the pending syncs; the Project's other rows
  # (Group, Router) are a scripted Salix's business, not this test's.
  defp drain! do
    from(r in ReconcileOutbox,
      where: r.status == "pending" and r.op != "sync_inbound_principals"
    )
    |> Repo.update_all(set: [status: "done"])

    {:ok, _count} = Reconciler.drain_once()
  end

  defp keys(names, connects \\ ["imc_f", "imc_l"]),
    do:
      Enum.sort(
        for name <- names, connect <- connects do
          "provider_user|#{connect}|ou_#{name}_#{connect}"
        end
      )

  describe "lead principals" do
    test "follow the explicit leads as they are when the sync runs", %{org: org} do
      {:ok, project} = Projects.create_project(org.id, %{name: "Sales"})
      group = project.salix_group_id
      [alice, bob, carol] = Enum.map(~w(alice bob carol), &user!/1)

      for user <- [alice, bob],
          do: {:ok, _} = Memberships.put_org_member(org.id, user.id, "member")

      # An org admin leads no Swarm by the org role alone, and a `user`
      # grant leads nothing either.
      {:ok, _} = Memberships.put_org_member(org.id, carol.id, "admin")
      {:ok, _} = Memberships.put_project_member(project.id, bob.id, "user")
      assert sync_rows(project.id) == 0

      # The reconciler applies the row the grant enqueued.
      {:ok, _} = Memberships.put_project_member(project.id, alice.id, "admin")
      assert sync_rows(project.id) == 1
      drain!()
      assert sync_rows(project.id) == 0
      assert_received {:update_group, ^group, %{"lead_principals" => leads} = attrs}
      assert leads == keys(["alice"])
      refute Map.has_key?(attrs, "inbound_whitelist")

      # Bob becomes a lead and Alice stops being one. Three writes leave two
      # rows: the newer one sees every later change.
      {:ok, _} = Memberships.put_project_member(project.id, bob.id, "admin")
      :ok = Memberships.remove_project_member(project.id, alice.id)
      {:ok, _} = Memberships.put_project_member(project.id, carol.id, "user")
      {:ok, _} = Memberships.put_project_member(project.id, carol.id, "admin")
      assert sync_rows(project.id) == 2
      drain!()
      assert_received {:update_group, ^group, %{"lead_principals" => leads}}
      assert leads == keys(["bob", "carol"])
      # The second row finds nothing changed and writes nothing.
      refute_received {:update_group, _, _}

      # A lead who leaves the organization leads nothing; back in it, they
      # lead again.
      assert {:ok, _} = Memberships.remove_org_member(org.id, bob.id, return_sync_status: true)
      drain!()
      assert_received {:update_group, ^group, %{"lead_principals" => leads}}
      assert leads == keys(["carol"])

      {:ok, _} = Memberships.put_org_member(org.id, bob.id, "member")
      assert sync_rows(project.id) == 1
      drain!()
      assert_received {:update_group, ^group, %{"lead_principals" => leads}}
      assert leads == keys(["bob", "carol"])
    end
  end

  describe "a cxo Swarm's whitelist" do
    test "is the organization owners, rebuilt from nothing on each sync", %{org: org} do
      {:ok, cxo} = Projects.create_project(org.id, %{name: "Board"}, kind: "cxo")
      group = cxo.salix_group_id

      # Creating it enqueues the first sync.
      assert sync_rows(cxo.id) == 1
      drain!()

      assert_received {:update_group, ^group,
                       %{"inbound_whitelist" => %{"restricted" => true, "members" => members}}}

      assert members == keys(["owner"])

      # A second owner joins; an owner whose email names nobody in the
      # directory is left out, the others are kept.
      dave = user!("dave")
      ghost = user!("ghost")
      Process.put(:directory, Map.delete(Process.get(:directory), ghost.email))
      {:ok, _} = Memberships.put_org_member(org.id, dave.id, "owner")
      {:ok, _} = Memberships.put_org_member(org.id, ghost.id, "owner")
      drain!()

      assert_received {:update_group, ^group,
                       %{"inbound_whitelist" => %{"restricted" => true, "members" => members}}}

      assert members == keys(["dave", "owner"])

      # Dave is a lead of the cxo Swarm while he is an owner.
      {:ok, _} = Memberships.put_project_member(cxo.id, dave.id, "admin")
      drain!()
      assert_received {:update_group, ^group, %{"lead_principals" => leads}}
      assert leads == keys(["dave"])

      # A demoted owner is gone after one run, from the members and the leads.
      {:ok, _} = Memberships.put_org_member(org.id, dave.id, "admin")
      drain!()

      assert_received {:update_group, ^group,
                       %{"inbound_whitelist" => %{"members" => members}, "lead_principals" => []}}

      assert members == keys(["owner"])

      # A connect record that storage did not return writes nothing at all,
      # for a retry: it is no answer about anyone.
      Process.put(:unreadable, ["imc_l"])
      {:ok, _} = Memberships.put_org_member(org.id, ghost.id, "admin")
      assert {:error, {:transient, {:connect_unavailable, :s3}}} = InboundPrincipals.sync(cxo.id)
      refute_received {:update_group, _, _}
    end

    test "a run whose memberships changed before it wrote runs again", %{org: org} do
      {:ok, cxo} = Projects.create_project(org.id, %{name: "Board"}, kind: "cxo")
      group = cxo.salix_group_id
      dave = user!("dave")
      {:ok, _} = Memberships.put_org_member(org.id, dave.id, "owner")

      # A run read Dave as an owner; he is demoted (and a concurrent run
      # wrote that) before this run writes its older answer.
      Process.put(:on_write, fn ->
        {:ok, _} = Memberships.put_org_member(org.id, dave.id, "admin")
      end)

      assert {:error, {:transient, :memberships_changed}} = InboundPrincipals.sync(cxo.id)
      assert_received {:update_group, ^group, %{"inbound_whitelist" => %{"members" => stale}}}
      assert stale == keys(["dave", "owner"])

      # The retry writes the current owners.
      assert {:ok, :synced} = InboundPrincipals.sync(cxo.id)
      assert_received {:update_group, ^group, %{"inbound_whitelist" => %{"members" => members}}}
      assert members == keys(["owner"])
    end

    test "a directory that does not answer keeps nobody who lost the role", %{org: org} do
      {:ok, cxo} = Projects.create_project(org.id, %{name: "Board"}, kind: "cxo")
      group = cxo.salix_group_id
      [dave, erin] = Enum.map(~w(dave erin), &user!/1)

      for user <- [dave, erin],
          do: {:ok, _} = Memberships.put_org_member(org.id, user.id, "owner")

      assert {:ok, :synced} = InboundPrincipals.sync(cxo.id)
      assert_received {:update_group, ^group, %{"inbound_whitelist" => %{"members" => members}}}
      assert members == keys(["dave", "erin", "owner"])

      # Dave is demoted while the Lark connect's directory keeps failing: he
      # is gone from both connects at once; Lark keeps only what it answered
      # (nothing) until the retry.
      {:ok, _} = Memberships.put_org_member(org.id, dave.id, "admin")
      Process.put(:broken, ["imc_l"])

      assert {:error, {:transient, {:connects_unread, ["imc_l"]}}} =
               InboundPrincipals.sync(cxo.id)

      assert_received {:update_group, ^group, %{"inbound_whitelist" => %{"members" => members}}}
      assert members == keys(["erin", "owner"], ["imc_f"])

      # Erin's email alone keeps failing on every connect; Dave, demoted
      # again after a promotion, is gone from every connect all the same.
      Process.delete(:broken)
      {:ok, _} = Memberships.put_org_member(org.id, dave.id, "owner")
      assert {:ok, :synced} = InboundPrincipals.sync(cxo.id)
      assert_received {:update_group, ^group, _}
      {:ok, _} = Memberships.put_org_member(org.id, dave.id, "admin")
      Process.put(:directory, Map.put(Process.get(:directory), erin.email, :fail))

      assert {:error, {:transient, {:connects_unread, ["imc_f", "imc_l"]}}} =
               InboundPrincipals.sync(cxo.id)

      assert_received {:update_group, ^group, %{"inbound_whitelist" => %{"members" => members}}}
      assert members == keys(["owner"])

      # Once the directory answers, everyone current is back.
      Process.put(:directory, Map.put(Process.get(:directory), erin.email, "ou_erin"))
      assert {:ok, :synced} = InboundPrincipals.sync(cxo.id)
      assert_received {:update_group, ^group, %{"inbound_whitelist" => %{"members" => members}}}
      assert members == keys(["erin", "owner"])
    end

    test "a change that finds two rows pending makes one of them due now", %{org: org} do
      {:ok, project} = Projects.create_project(org.id, %{name: "Ops"})
      for _ <- 1..2, do: :ok = InboundPrincipals.enqueue(project.id)

      from(r in ReconcileOutbox, where: r.op == "sync_inbound_principals")
      |> Repo.update_all(
        set: [attempts: 4, payload: %{"project_id" => project.id, "last_tried_at_ms" => 1}]
      )

      :ok = InboundPrincipals.enqueue(project.id)

      # No third row; one of the two is due now, its backoff gone.
      assert [{0, nil}, {4, 1}] =
               from(r in ReconcileOutbox,
                 where: r.op == "sync_inbound_principals" and r.aggregate_id == ^project.id,
                 select: {r.attempts, fragment("(?->>'last_tried_at_ms')::bigint", r.payload)}
               )
               |> Repo.all()
               |> Enum.sort()
    end

    test "a retried sync waits before it runs again", %{org: org, owner: owner} do
      {:ok, cxo} = Projects.create_project(org.id, %{name: "Board"}, kind: "cxo")
      Process.put(:directory, Map.put(Process.get(:directory), owner.email, :fail))

      drain!()

      assert [%{attempts: 1}] =
               Repo.all(
                 from(r in ReconcileOutbox,
                   where: r.op == "sync_inbound_principals" and r.aggregate_id == ^cxo.id
                 )
               )

      # Due again only after its backoff.
      assert {:ok, 0} = Reconciler.drain_once()

      # Its last try 5 s ago: it is due.
      tried = SystemsClock.system_time(:millisecond) - 5_000

      from(r in ReconcileOutbox, where: r.op == "sync_inbound_principals")
      |> Repo.update_all(set: [payload: %{"project_id" => cxo.id, "last_tried_at_ms" => tried}])

      Process.put(:directory, %{owner.email => "ou_owner"})
      assert {:ok, 1} = Reconciler.drain_once()
      assert sync_rows(cxo.id) == 0
    end
  end

  describe "sending work to a Swarm" do
    test "while the whitelist is on, only an owner or an explicit grant holder may send", %{
      org: org,
      owner: owner
    } do
      {:ok, project} = Projects.create_project(org.id, %{name: "Ops"})
      admin = user!("admin")
      {:ok, _} = Memberships.put_org_member(org.id, admin.id, "admin")

      # Off: the caller's own access check decides.
      assert :ok = InboundPrincipals.authorize_sender(project, admin.id)

      Process.put(
        {:get_group, project.salix_group_id},
        {:ok, %{"inbound_whitelist" => %{"restricted" => true, "members" => []}}}
      )

      assert {:error, :inbound_whitelist_denied} =
               InboundPrincipals.authorize_sender(project, admin.id)

      assert :ok = InboundPrincipals.authorize_sender(project, owner.id)

      {:ok, _} = Memberships.put_project_member(project.id, admin.id, "user")
      assert :ok = InboundPrincipals.authorize_sender(project, admin.id)

      # A Group that cannot be read fails closed.
      Process.put({:get_group, project.salix_group_id}, {:error, :timeout})

      assert {:error, :bft_subsystem_unavailable} =
               InboundPrincipals.authorize_sender(project, owner.id)

      # A cxo Swarm is locked whatever its Group says or whether it can be read.
      {:ok, cxo} = Projects.create_project(org.id, %{name: "Board"}, kind: "cxo")
      Process.put({:get_group, cxo.salix_group_id}, {:error, :timeout})
      assert :ok = InboundPrincipals.authorize_sender(cxo, owner.id)

      assert {:error, :inbound_whitelist_denied} =
               InboundPrincipals.authorize_sender(cxo, admin.id)
    end
  end

  describe "department_principals sync" do
    test "expands Feishu and Lark department rules without overwriting manual members, and preserves existing keys on directory outage",
         %{org: org} do
      {:ok, project} = Projects.create_project(org.id, %{name: "Eng"})
      group = project.salix_group_id
      drain!()

      rules = [
        %{"connect_id" => "imc_f", "department_id" => "od_eng", "include_children" => true},
        %{"connect_id" => "imc_l", "department_id" => "od_eng_l", "include_children" => false}
      ]

      Process.put({:group, group}, %{
        "inbound_whitelist" => %{
          "restricted" => true,
          "members" => ["provider_user|imc_f|ou_manual"],
          "departments" => rules
        }
      })

      Process.put(:dept_members, %{
        {"imc_f", "od_eng"} => ["ou_dev1", "ou_dev2"],
        {"imc_l", "od_eng_l"} => ["ou_lark1"]
      })

      assert {:ok, {:reschedule, delay_ms}} = InboundPrincipals.sync(project.id)
      assert is_integer(delay_ms) and delay_ms > 0

      assert_received {:update_group, ^group,
                       %{
                         "department_principals" => [
                           "provider_user|imc_f|ou_dev1",
                           "provider_user|imc_f|ou_dev2",
                           "provider_user|imc_l|ou_lark1"
                         ]
                       } = written}

      # Each rule's outcome is kept for the Data policy page.
      assert %{"departments" => status, "unresolved" => 0, "truncated" => false} =
               written["inbound_sync"]

      assert status == [
               %{
                 "connect_id" => "imc_f",
                 "department_id" => "od_eng",
                 "count" => 2,
                 "status" => "ok",
                 "reason" => ""
               },
               %{
                 "connect_id" => "imc_l",
                 "department_id" => "od_eng_l",
                 "count" => 1,
                 "status" => "ok",
                 "reason" => ""
               }
             ]

      # Manual members in inbound_whitelist are never overwritten by sync.
      refute Map.has_key?(written, "inbound_whitelist")

      # When imc_f transiently fails, its existing keys are preserved while imc_l updates.
      Process.put(:dept_broken, ["imc_f"])
      Process.put(:dept_members, %{{"imc_l", "od_eng_l"} => ["ou_lark2"]})

      assert {:error, {:transient, {:connects_unread, ["imc_f"]}}} =
               InboundPrincipals.sync(project.id)

      assert_received {:update_group, ^group,
                       %{
                         "department_principals" => [
                           "provider_user|imc_f|ou_dev1",
                           "provider_user|imc_f|ou_dev2",
                           "provider_user|imc_l|ou_lark2"
                         ],
                         "inbound_sync" => %{"departments" => [failed, _ok]}
                       }}

      assert %{"status" => "failed", "reason" => "directory_incomplete"} = failed

      # Removing all department rules clears department_principals.
      Process.put(:dept_broken, [])

      Process.put(
        {:group, group},
        Process.get({:group, group})
        |> put_in(["inbound_whitelist", "departments"], [])
      )

      assert {:ok, :synced} = InboundPrincipals.sync(project.id)
      assert_received {:update_group, ^group, %{"department_principals" => []}}

      # The same outcome again writes nothing, though the run is later.
      assert {:ok, :unchanged} = InboundPrincipals.sync(project.id)
      refute_received {:update_group, _, _}
    end

    test "marks a rule cut at the bound and counts leads no directory names", %{org: org} do
      {:ok, project} = Projects.create_project(org.id, %{name: "Ops"})
      group = project.salix_group_id

      # A lead whose email no connect's directory knows.
      {:ok, ghost} = Accounts.create_user(%{email: "ghost-#{uniq()}@acme.test", name: "ghost"})
      {:ok, _} = Memberships.put_org_member(org.id, ghost.id, "member")
      {:ok, _} = Memberships.put_project_member(project.id, ghost.id, "admin")
      drain!()
      assert_received {:update_group, ^group, %{"inbound_sync" => %{"unresolved" => 2}}}

      rule = %{"connect_id" => "imc_f", "department_id" => "od_all", "include_children" => true}

      Process.put({:group, group}, %{
        "inbound_whitelist" => %{"restricted" => true, "members" => [], "departments" => [rule]}
      })

      Process.put(:dept_members, %{
        {"imc_f", "od_all"} => for(n <- 1..2_001, do: "ou_#{1_000_000 + n}")
      })

      assert {:ok, {:reschedule, delay_ms}} = InboundPrincipals.sync(project.id)
      assert is_integer(delay_ms) and delay_ms > 0

      assert_received {:update_group, ^group,
                       %{
                         "department_principals" => kept,
                         "inbound_sync" => %{
                           "departments" => [%{"status" => "truncated", "count" => 2_001}]
                         }
                       }}

      assert length(kept) == 2_000
    end

    test "reschedules periodic department refresh via Reconciler and clears not_before_ms on new enqueue",
         %{org: org} do
      {:ok, project} = Projects.create_project(org.id, %{name: "PeriodicDept"})
      group = project.salix_group_id
      drain!()

      rule = %{
        "connect_id" => "imc_f",
        "department_id" => "od_periodic",
        "include_children" => true
      }

      Process.put({:group, group}, %{
        "inbound_whitelist" => %{
          "restricted" => true,
          "members" => [],
          "departments" => [rule]
        }
      })

      Process.put(:dept_members, %{{"imc_f", "od_periodic"} => ["ou_p1"]})

      assert :ok = InboundPrincipals.enqueue(project.id)
      assert {:ok, 1} = Reconciler.drain_once(limit: 10)

      assert_received {:update_group, ^group,
                       %{"department_principals" => ["provider_user|imc_f|ou_p1"]}}

      # Periodic refresh row is deferred into the future, so an immediate drain does not re-run it.
      assert {:ok, 0} = Reconciler.drain_once(limit: 10)
      refute_received {:update_group, ^group, _}
    end
  end
end
