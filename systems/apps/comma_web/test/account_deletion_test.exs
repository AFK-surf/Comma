defmodule CommaWeb.AccountDeletionTest do
  use Comma.DataCase, async: false
  use SalixAgent.TestSupport.Settle, scope: ["Elixir.CommaWeb", "Elixir.Comma", "Elixir.Salix"]

  alias Comma.Accounts
  alias Comma.Accounts.{Identity, Repository, User}
  alias Comma.AuthChallengeStore.Redis
  alias Comma.Billing.SignupCredits
  alias Comma.Data.{ExternalOperation, Workspace, WorkspaceMembership}

  setup do
    unless SystemsRuntime.Proc.whereis(BillingCore.Repo), do: start_supervised!(BillingCore.Repo)
    billing_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(BillingCore.Repo, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(billing_owner)

      if SystemsRuntime.Proc.whereis(BillingCore.Repo),
        do: Ecto.Adapters.SQL.Sandbox.mode(BillingCore.Repo, :auto)
    end)

    previous = SystemsRuntime.fetch_env!(:comma_core, :auth)
    prefix = "deletion-#{SystemsRuntime.Proc.unique_integer([:positive])}"
    url = System.get_env("COMMA_TEST_REDIS_URL", "redis://127.0.0.1:6379/0")

    SystemsRuntime.put_env(
      :comma_core,
      :auth,
      Keyword.merge(previous,
        challenge_store: Redis,
        redis_url: url,
        redis_key_prefix: prefix,
        email_delivery: Comma.EmailDelivery.Logger,
        expose_codes: true,
        resend_cooldown_seconds: 0,
        email_request_limit: 100,
        ip_request_limit: 100,
        verification_failure_limit: 10,
        challenge_ttl_seconds: 60
      )
    )

    start_supervised!({Redix, {url, [name: Redis.connection_name(), sync_connect: true]}})
    on_exit(fn -> SystemsRuntime.put_env(:comma_core, :auth, previous) end)

    email = "person-#{prefix}@comma.test"
    {:ok, user} = Accounts.create_user(%{"email" => email, "name" => "Person"})
    {:ok, session} = Accounts.create_session(user["id"])
    workspace = insert_workspace!(user["id"])

    %{user: user, email: email, token: session["token"], workspace: workspace, prefix: prefix}
  end

  test "account deletion records and retires hosted collaboration isolated Salix groups", ctx do
    collab_group_id = "grp_collab_#{ctx.prefix}"
    now = SystemsClock.utc_now()

    Repo.insert!(%Comma.Data.TaskCollaborator{
      id: "tcb_del_#{ctx.prefix}",
      workspace_id: ctx.workspace.id,
      group_id: collab_group_id,
      conversation_id: "cnv_del_#{ctx.prefix}",
      title: "Shared Task",
      host_user_id: ctx.user["id"],
      invited_email: "guest@example.com",
      status: "active",
      inserted_at: now,
      updated_at: now
    })

    Repo.insert!(%Comma.Data.CollaborationGuestSession{
      id: "cgs_del_#{ctx.prefix}",
      collaborator_id: "tcb_del_#{ctx.prefix}",
      workspace_id: ctx.workspace.id,
      group_id: collab_group_id,
      conversation_id: "cnv_del_#{ctx.prefix}",
      email: "guest@example.com",
      token_hash: "hash_#{ctx.prefix}",
      expires_at: DateTime.add(now, 86_400, :second),
      inserted_at: now,
      updated_at: now
    })

    challenge = call(:post, "/v1/comma/me/account-deletion/code", %{}, ctx.token) |> json()

    deleted =
      call(
        :post,
        "/v1/comma/me/account-deletion",
        %{"challenge_id" => challenge["challenge_id"], "code" => challenge["code"]},
        ctx.token
      )

    assert deleted.status == 200
    {:ok, scheduled_at, 0} = DateTime.from_iso8601(json(deleted)["deletion_scheduled_at"])

    Comma.AccountDeletion.delete_due(scheduled_at)

    # Collaborator rows and guest sessions are cascade-deleted, and the isolated
    # collaboration group is recorded in the operation metadata for async retirement.
    refute Repo.get(Comma.Data.TaskCollaborator, "tcb_del_#{ctx.prefix}")
    refute Repo.get(Comma.Data.CollaborationGuestSession, "cgs_del_#{ctx.prefix}")

    op = Repo.get!(ExternalOperation, "op_account_deletion_" <> ctx.user["id"])

    assert op.metadata["collaboration_groups"] == [
             %{
               "group_id" => collab_group_id,
               "salix_tenant_id" => ctx.workspace.salix_tenant_id
             }
           ]
  end

  test "a user deletes their account with the code mailed to them", ctx do
    {:ok, _identity} =
      Repository.ensure_identity(ctx.user["id"], %{
        provider: "apple",
        issuer: "https://appleid.apple.com",
        subject: "apple-#{ctx.prefix}",
        email_snapshot: ctx.email,
        email_verified: true
      })

    app =
      Repo.insert!(%Comma.MiniApps.App{
        id: "00000000-0000-4000-8000-0000000000a1",
        slug: "acctdel1",
        workspace_id: ctx.workspace.id,
        group_id: ctx.workspace.salix_group_id,
        created_by: ctx.user["id"],
        name: "App",
        repo_owner: "person",
        repo_name: "comma-app-acctdel1",
        visibility: "link"
      })

    link =
      Repo.insert!(%Comma.MiniApps.Link{
        id: "00000000-0000-4000-8000-0000000000b1",
        app_id: app.id,
        token: "link-#{ctx.prefix}",
        created_by: ctx.user["id"]
      })

    challenge = call(:post, "/v1/comma/me/account-deletion/code", %{}, ctx.token) |> json()
    assert is_binary(challenge["code"])

    wrong = if challenge["code"] == "000000", do: "111111", else: "000000"

    assert call(
             :post,
             "/v1/comma/me/account-deletion",
             %{
               "challenge_id" => challenge["challenge_id"],
               "code" => wrong
             },
             ctx.token
           ).status == 400

    assert call(:get, "/v1/comma/auth/session", nil, ctx.token).status == 200

    deleted =
      call(
        :post,
        "/v1/comma/me/account-deletion",
        %{
          "challenge_id" => challenge["challenge_id"],
          "code" => challenge["code"]
        },
        ctx.token
      )

    assert deleted.status == 200
    assert %{"deleted" => true, "deletion_scheduled_at" => scheduled} = json(deleted)
    {:ok, scheduled_at, 0} = DateTime.from_iso8601(scheduled)

    # Every credential of the account stops working at once.
    assert call(:get, "/v1/comma/auth/session", nil, ctx.token).status == 401

    # Nothing is deleted for seven days.
    pending = Repo.get!(User, ctx.user["id"])
    assert pending.status == "active"
    assert pending.email == ctx.email
    assert pending.deletion_scheduled_at == scheduled_at
    Comma.AccountDeletion.delete_due(DateTime.add(scheduled_at, -1))
    assert Repo.get!(User, ctx.user["id"]).status == "active"
    assert Repo.get!(Workspace, ctx.workspace.id).status == "active"

    Comma.AccountDeletion.delete_due(scheduled_at)

    stored = Repo.get!(User, ctx.user["id"])
    assert stored.status == "deleted"
    assert stored.email =~ ~r/^d-[0-9a-f]{24}@deleted\.comma\.invalid$/
    assert is_nil(stored.name)
    assert %DateTime{} = stored.deleted_at
    refute Repo.exists?(from(i in Identity, where: i.user_id == ^ctx.user["id"]))
    assert Repo.get!(Workspace, ctx.workspace.id).status == "deleted"

    # The Workspace's Mini Apps go with it, and their share link stops.
    assert Repo.get!(Comma.MiniApps.App, app.id).status == "deleted"
    assert %DateTime{} = Repo.get!(Comma.MiniApps.Link, link.id).revoked_at

    # The email is free for a new account, which gets no registration credits.
    assert Comma.AccountDeletion.deleted_email?(ctx.email)
    {:ok, again} = Accounts.get_or_create_user_by_email(ctx.email)
    refute again["id"] == ctx.user["id"]
    previous_selfhost = SystemsRuntime.get_env(:comma_core, :selfhost)
    SystemsRuntime.put_env(:comma_core, :selfhost, false)
    on_exit(fn -> SystemsRuntime.put_env(:comma_core, :selfhost, previous_selfhost) end)
    second = insert_workspace!(again["id"])
    :ok = ensure_billing_account(second)
    assert :ok = SignupCredits.ensure(%{"id" => second.id, "owner_user_id" => again["id"]})

    assert [] ==
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT id FROM credit_grants WHERE source_type = 'comma_signup' AND source_id = $1",
               [again["id"]]
             ).rows

    operation =
      Repo.one!(
        from(o in ExternalOperation,
          where: o.operation_type == "account_deletion" and o.owner_id == ^ctx.user["id"]
        )
      )

    assert operation.metadata["workspace_ids"] == [ctx.workspace.id]

    assert {:ok, %ExternalOperation{status: "succeeded"}} =
             Comma.Workers.AccountDeletion.run(operation.operation_id)
  end

  test "account deletion preserves team blocked grants, declines pending incoming requests, and broadcasts updates",
       ctx do
    {:ok, colleague} = Accounts.create_user(%{"email" => "del-peer-#{ctx.prefix}@comma.test"})
    org_id = "org_del_#{ctx.prefix}"
    tenant = SalixStore.Ids.new_tenant_id()

    {:ok, team} =
      Comma.TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Delete Corp",
        org_salix_tenant_id: tenant,
        bft_user_id: "bft_del_owner_#{ctx.prefix}",
        comma_user_id: ctx.user["id"],
        binding_id: "bnd_del_owner_#{ctx.prefix}",
        binding_version: 1
      })

    {:ok, peer_team} =
      Comma.TeamWorkspaces.provision_for_member(%{
        org_id: org_id,
        org_name: "Delete Corp",
        org_salix_tenant_id: tenant,
        bft_user_id: "bft_del_peer_#{ctx.prefix}",
        comma_user_id: colleague["id"],
        binding_id: "bnd_del_peer_#{ctx.prefix}",
        binding_version: 1
      })

    Repo.update_all(from(w in Workspace, where: w.id in ^[team["id"], peer_team["id"]]),
      set: [status: "active"]
    )

    assert {:ok, %{"blocked" => true}} =
             Comma.TaskRequests.block_colleague(ctx.user, %{}, team["id"], colleague["id"])

    personal_req =
      Repo.insert!(%Comma.Data.TaskRequest{
        id: "trq_del_p_#{ctx.prefix}",
        workspace_id: ctx.workspace.id,
        sender_user_id: colleague["id"],
        client_request_id: "del-p-#{ctx.prefix}",
        title: "Personal pending",
        content: "Please check",
        status: "pending",
        expires_at: DateTime.add(SystemsClock.utc_now(), 3600, :second)
      })

    :ok = Comma.TeamWorkspaces.subscribe_colleagues(peer_team)
    :ok = Comma.TaskRequests.subscribe_sent(colleague, nil)

    challenge = call(:post, "/v1/comma/me/account-deletion/code", %{}, ctx.token) |> json()

    deleted =
      call(
        :post,
        "/v1/comma/me/account-deletion",
        %{"challenge_id" => challenge["challenge_id"], "code" => challenge["code"]},
        ctx.token
      )

    assert deleted.status == 200
    {:ok, scheduled_at, 0} = DateTime.from_iso8601(json(deleted)["deletion_scheduled_at"])
    assert :ok = Comma.AccountDeletion.delete_due(scheduled_at)

    # Blocked grant survives team workspace suspension on account deletion.
    assert Repo.exists?(
             from(g in Comma.Data.TaskRequestGrant,
               where:
                 g.workspace_id == ^team["id"] and g.grantee_user_id == ^colleague["id"] and
                   g.status == "blocked"
             )
           )

    # Pending personal incoming request is declined.
    assert Repo.get!(Comma.Data.TaskRequest, personal_req.id).status == "declined"

    # Real-time invalidations are broadcast post-commit.
    colleague_id = colleague["id"]
    assert_received {:team_colleagues_changed, ^org_id}
    assert_received {:sent_task_requests_changed, ^colleague_id}
  end

  defmodule SoleOwnerBridge do
    @moduledoc false
    def answer(result), do: Process.put({__MODULE__, :result}, result)
    def sole_owner_orgs_for_comma_user(_comma_user_id), do: Process.get({__MODULE__, :result})
  end

  test "the only owner of a CFT organization deletes the account after another owner joins",
       ctx do
    previous = SystemsRuntime.get_env(:comma_core, :cft_bridge_mod)
    SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, SoleOwnerBridge)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:comma_core, :cft_bridge_mod, previous),
        else: SystemsRuntime.delete_env(:comma_core, :cft_bridge_mod)
    end)

    code_path = "/v1/comma/me/account-deletion/code"

    # Without a Team Workspace the account owns no organization: CFT is not asked.
    SoleOwnerBridge.answer({:error, :bft_subsystem_unavailable})
    assert call(:post, code_path, %{}, ctx.token).status == 200

    {:ok, team} =
      Comma.TeamWorkspaces.provision_for_member(%{
        org_id: "org_sole_#{ctx.prefix}",
        org_name: "Sole Corp",
        org_salix_tenant_id: SalixStore.Ids.new_tenant_id(),
        bft_user_id: "bft_sole_#{ctx.prefix}",
        comma_user_id: ctx.user["id"],
        binding_id: "bnd_sole_#{ctx.prefix}",
        binding_version: 1
      })

    from(w in Workspace, where: w.id == ^team["id"]) |> Repo.update_all(set: [status: "active"])

    # With one, an unreachable CFT fails closed.
    unavailable = call(:post, code_path, %{}, ctx.token)
    assert unavailable.status == 503
    assert json(unavailable)["error"] == "bft_subsystem_unavailable"

    org = %{org_id: "org_sole_#{ctx.prefix}", org_name: "Sole Corp", org_slug: "sole-corp"}
    SoleOwnerBridge.answer({:ok, [org]})
    blocked = call(:post, code_path, %{}, ctx.token)
    assert blocked.status == 409

    assert json(blocked) == %{
             "error" => "sole_owner_must_transfer",
             "orgs" => [%{"id" => org.org_id, "name" => "Sole Corp", "slug" => "sole-corp"}]
           }

    # A code mailed before the User became the sole owner does not confirm either.
    SoleOwnerBridge.answer({:ok, []})
    challenge = call(:post, code_path, %{}, ctx.token) |> json()
    confirm = %{"challenge_id" => challenge["challenge_id"], "code" => challenge["code"]}

    SoleOwnerBridge.answer({:ok, [org]})
    refused = call(:post, "/v1/comma/me/account-deletion", confirm, ctx.token)
    assert refused.status == 409
    assert json(refused)["error"] == "sole_owner_must_transfer"
    assert is_nil(Repo.get!(User, ctx.user["id"]).deletion_scheduled_at)

    SoleOwnerBridge.answer({:ok, []})
    assert call(:post, "/v1/comma/me/account-deletion", confirm, ctx.token).status == 200
    assert %DateTime{} = Repo.get!(User, ctx.user["id"]).deletion_scheduled_at
  end

  test "signing in again within the seven days takes the deletion back", ctx do
    challenge = call(:post, "/v1/comma/me/account-deletion/code", %{}, ctx.token) |> json()

    scheduled =
      call(
        :post,
        "/v1/comma/me/account-deletion",
        %{"challenge_id" => challenge["challenge_id"], "code" => challenge["code"]},
        ctx.token
      )
      |> json()

    {:ok, scheduled_at, 0} = DateTime.from_iso8601(scheduled["deletion_scheduled_at"])

    # A support session issued by operators does not take it back.
    {:ok, _ops} = Comma.Admin.create_session(ctx.user["id"], %{})
    refute is_nil(Repo.get!(User, ctx.user["id"]).deletion_scheduled_at)

    {:ok, _session} = Accounts.create_session(ctx.user["id"])
    assert is_nil(Repo.get!(User, ctx.user["id"]).deletion_scheduled_at)

    Comma.AccountDeletion.delete_due(DateTime.add(scheduled_at, 1))
    stored = Repo.get!(User, ctx.user["id"])
    assert stored.status == "active"
    assert stored.email == ctx.email
    assert Repo.get!(Workspace, ctx.workspace.id).status == "active"
  end

  test "a subscription that still renews blocks deletion until renewal is cancelled", ctx do
    subscription = subscribe!(ctx.workspace)

    blocked = call(:post, "/v1/comma/me/account-deletion/code", %{}, ctx.token)
    assert blocked.status == 409
    assert json(blocked)["error"] == "subscription_active"

    challenge_blocked =
      call(
        :post,
        "/v1/comma/me/account-deletion",
        %{"challenge_id" => "x", "code" => "123456"},
        ctx.token
      )

    assert challenge_blocked.status == 409

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_subscriptions SET source_metadata = source_metadata || '{\"cancel_at_period_end\": true}'::jsonb WHERE id = $1",
      [subscription]
    )

    challenge = call(:post, "/v1/comma/me/account-deletion/code", %{}, ctx.token) |> json()

    assert call(
             :post,
             "/v1/comma/me/account-deletion",
             %{
               "challenge_id" => challenge["challenge_id"],
               "code" => challenge["code"]
             },
             ctx.token
           ).status == 200

    # The subscription is left to end on its own.
    assert [["active"]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT status FROM billing_subscriptions WHERE id = $1",
               [subscription]
             ).rows
  end

  test "AccountDeletion succeeds across multiple workspaces when first tenant has an unassign_unconfirmed Colab lease without resetting its 7-day TTL",
       ctx do
    prev_salix_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    prev_colab_oauth = SystemsRuntime.get_env(:salix_agent, :colab_oauth)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)

    SystemsRuntime.put_env(:salix_agent, :colab_oauth,
      client_id: "test-colab-client-id",
      client_secret: "test-secret",
      redirect_uri: "https://sdk.cloud.google.com/applicationdefaultauthcode.html",
      auth_uri: "https://accounts.google.com/o/oauth2/auth",
      token_uri: "https://oauth2.googleapis.com/token",
      userinfo_uri: "https://www.googleapis.com/oauth2/v2/userinfo",
      colab_base_url: "https://colab.research.google.com",
      req_options: [
        plug: fn conn ->
          now = SystemsClock.system_time(:second)

          case conn.request_path do
            "/token" ->
              header =
                Base.url_encode64(Jason.encode!(%{"alg" => "RS256", "typ" => "JWT"}),
                  padding: false
                )

              payload =
                Base.url_encode64(
                  Jason.encode!(%{
                    "iss" => "https://accounts.google.com",
                    "aud" => "test-colab-client-id",
                    "sub" => "sub-acct-del-unconfirmed",
                    "email" => "acctdel@gmail.com",
                    "exp" => now + 3600
                  }),
                  padding: false
                )

              Plug.Conn.send_resp(
                conn |> Plug.Conn.put_resp_content_type("application/json"),
                200,
                Jason.encode!(%{
                  "access_token" => "ya29.acctdel",
                  "refresh_token" => "1//refresh-acctdel",
                  "expires_in" => 3600,
                  "token_type" => "Bearer",
                  "scope" =>
                    "openid https://www.googleapis.com/auth/userinfo.email https://www.googleapis.com/auth/colaboratory",
                  "id_token" => "#{header}.#{payload}.sig"
                })
              )

            "/tun/m/ccu-info" ->
              Plug.Conn.send_resp(
                conn |> Plug.Conn.put_resp_content_type("application/json"),
                200,
                ")]}\'\n" <>
                  Jason.encode!(%{"currentBalance" => 100.0, "consumptionRateHourly" => 1.0})
              )

            _ ->
              Plug.Conn.send_resp(conn, 404, "not found")
          end
        end
      ]
    )

    on_exit(fn ->
      if is_nil(prev_salix_client),
        do: SystemsRuntime.delete_env(:comma_core, :salix_client),
        else: SystemsRuntime.put_env(:comma_core, :salix_client, prev_salix_client)

      if is_nil(prev_colab_oauth),
        do: SystemsRuntime.delete_env(:salix_agent, :colab_oauth),
        else: SystemsRuntime.put_env(:salix_agent, :colab_oauth, prev_colab_oauth)
    end)

    ws1 = ctx.workspace
    ws2 = insert_workspace!(ctx.user["id"])

    # Create a Colab account in ws1's (tenant_id, group_id) via single-authority Postgres flow,
    # insert a lease, mark unassign_unconfirmed, then delete account.
    {:ok, attempt} =
      SalixAgent.Colab.Account.start_oauth_attempt(
        ws1.salix_tenant_id,
        ws1.salix_group_id,
        ctx.user["id"],
        operation: :install
      )

    state = URI.decode_query(URI.parse(attempt.authorize_url).query)["state"]

    {:ok, %{binding_id: binding_id}} =
      SalixAgent.Colab.Account.complete_oauth_attempt(
        ws1.salix_tenant_id,
        ws1.salix_group_id,
        ctx.user["id"],
        attempt.attempt_id,
        "https://sdk.cloud.google.com/applicationdefaultauthcode.html?code=4/del-code&state=#{state}",
        operation: :install
      )

    spec = %{variant: "GPU", accelerator: "G4", high_mem: false}

    {:ok, lease, _} =
      SalixAgent.Colab.Leases.insert_assigning(
        ws1.salix_tenant_id,
        ws1.salix_group_id,
        "session:ag:del",
        nil,
        binding_id,
        spec
      )

    {:ok, active} =
      SalixAgent.Colab.Leases.promote_active(
        lease.vm_id,
        1,
        "m-s-acct-del-1",
        "https://abc.prod.colab.dev"
      )

    {:ok, unconfirmed} =
      SalixAgent.Colab.Leases.mark_unassign_unconfirmed(
        active.vm_id,
        active.generation,
        "authorization_revoked"
      )

    orig_reap_after = unconfirmed.reap_after

    on_exit(fn ->
      for table <- [
            "colab_vm_leases",
            "colab_accounts",
            "colab_group_install_states",
            "colab_oauth_attempts"
          ] do
        _ =
          SalixStore.Repo.query(
            "DELETE FROM #{table} WHERE tenant_id IN ($1, $2)",
            [ws1.salix_tenant_id, ws2.salix_tenant_id]
          )
      end

      _ =
        SalixStore.Repo.query(
          "DELETE FROM colab_retired_scopes WHERE scope_key IN ($1, $2)",
          ["tenant:" <> ws1.salix_tenant_id, "tenant:" <> ws2.salix_tenant_id]
        )
    end)

    # Mark both workspaces deleted and create the AccountDeletion external operation
    for ws <- [ws1, ws2] do
      Repo.update!(Ecto.Changeset.change(ws, status: "deleted"))
    end

    op_id = "acct-del-colab-#{ctx.prefix}"

    Repo.insert!(
      ExternalOperation.changeset(%ExternalOperation{}, %{
        operation_id: op_id,
        operation_type: "account_deletion",
        owner_type: "user",
        owner_id: ctx.user["id"],
        external_idempotency_key: op_id,
        generation: 1,
        status: "pending",
        metadata: %{"workspace_ids" => Enum.sort([ws1.id, ws2.id])}
      })
    )

    # Run AccountDeletion with final_attempt?: true -> MUST succeed across BOTH workspaces!
    assert {:ok,
            %ExternalOperation{
              status: "succeeded",
              metadata: %{"terminal_evidence" => %{"workspaces" => 2}}
            }} =
             Comma.Workers.AccountDeletion.run(op_id, final_attempt?: true)

    # unassign_unconfirmed lease row MUST remain untouched with its 7-day reap_after preserved
    assert {:ok, after_retire} = SalixAgent.Colab.Leases.get_by_id(unconfirmed.vm_id)
    assert after_retire.state == "unassign_unconfirmed"
    assert after_retire.reap_after == orig_reap_after

    # Tenant retirement fence MUST block late first-connects
    assert {:error, :scope_retired} =
             SalixAgent.Colab.Account.start_oauth_attempt(
               ws1.salix_tenant_id,
               ws1.salix_group_id,
               ctx.user["id"],
               operation: :install
             )
  end

  test "deleting an account with Apple login sessions clears login_identity_id before removing identities",
       ctx do
    {:ok, identity} =
      %Identity{}
      |> Identity.changeset(%{
        user_id: ctx.user["id"],
        provider: "apple",
        issuer: "https://appleid.apple.com",
        subject: "apple-sub-#{ctx.prefix}",
        email_snapshot: ctx.email,
        email_verified: true,
        last_authenticated_at: SystemsClock.utc_now()
      })
      |> Repo.insert()

    {:ok, issued} =
      Comma.Accounts.SessionIssuer.issue(ctx.user,
        auth_method: "apple",
        login_identity_id: identity.id
      )

    challenge = call(:post, "/v1/comma/me/account-deletion/code", %{}, ctx.token) |> json()

    deleted =
      call(
        :post,
        "/v1/comma/me/account-deletion",
        %{"challenge_id" => challenge["challenge_id"], "code" => challenge["code"]},
        ctx.token
      )

    assert deleted.status == 200
    {:ok, scheduled_at, 0} = DateTime.from_iso8601(json(deleted)["deletion_scheduled_at"])

    assert :ok = Comma.AccountDeletion.delete_due(scheduled_at)

    assert Repo.get!(User, ctx.user["id"]).status == "deleted"
    refute Repo.exists?(from(i in Identity, where: i.user_id == ^ctx.user["id"]))
    refute Repo.get(Comma.Accounts.AuthSession, issued["session_id"])
  end

  defmodule OauthCallbacks do
    @moduledoc false
    @behaviour Boruta.Oauth.Application
    @impl true
    def authorize_success(_conn, response), do: {:authorize_success, response}
    @impl true
    def authorize_error(_conn, error), do: {:authorize_error, error}
    @impl true
    def token_success(_conn, response), do: {:token_success, response}
    @impl true
    def token_error(_conn, error), do: {:token_error, error}
    @impl true
    def preauthorize_success(_conn, response), do: {:preauthorize_success, response}
    @impl true
    def preauthorize_error(_conn, error), do: {:preauthorize_error, error}
    @impl true
    def introspect_success(_conn, response), do: {:introspect_success, response}
    @impl true
    def introspect_error(_conn, error), do: {:introspect_error, error}
    @impl true
    def revoke_success(_conn), do: :revoke_success
    @impl true
    def revoke_error(_conn, error), do: {:revoke_error, error}
  end

  test "scheduling account deletion revokes OAuth IdP tokens, clears authorize requests, and blocks ResourceOwners",
       ctx do
    previous_oauth = SystemsRuntime.get_env(:comma_core, :oauth_idp)

    SystemsRuntime.put_env(:comma_core, :oauth_idp,
      kek: :crypto.hash(:sha256, "account-deletion-oauth-kek")
    )

    on_exit(fn ->
      if is_nil(previous_oauth),
        do: SystemsRuntime.delete_env(:comma_core, :oauth_idp),
        else: SystemsRuntime.put_env(:comma_core, :oauth_idp, previous_oauth)
    end)

    _kid = Comma.OauthIdp.SigningKeys.provision_initial!()

    redirect_uri = "https://oauth-del.example.com/callback"

    {:ok, client} =
      Boruta.Ecto.Admin.create_client(%{
        name: "del-app-#{ctx.prefix}",
        redirect_uris: [redirect_uri],
        supported_grant_types: ["authorization_code"],
        access_token_ttl: 600,
        authorization_code_ttl: 60,
        id_token_ttl: 600,
        id_token_signature_alg: "RS256",
        pkce: true
      })

    code_verifier = Base.url_encode64(SystemsRuntime.Proc.random_bytes(48), padding: false)

    code_challenge =
      :sha256 |> :crypto.hash(code_verifier) |> Base.url_encode64(padding: false)

    authorize_conn =
      Plug.Test.conn(:get, "/oauth2/authorize", %{
        "response_type" => "code",
        "client_id" => client.id,
        "redirect_uri" => redirect_uri,
        "scope" => "openid",
        "state" => "s",
        "nonce" => "n",
        "code_challenge" => code_challenge,
        "code_challenge_method" => "S256"
      })
      |> Plug.Conn.fetch_query_params()

    {:authorize_success, %Boruta.Oauth.AuthorizeResponse{code: code}} =
      Boruta.Oauth.authorize(
        authorize_conn,
        Comma.OauthIdp.ResourceOwners.to_resource_owner(ctx.user),
        OauthCallbacks
      )

    token_conn =
      Plug.Test.conn(:post, "/oauth2/token", %{
        "grant_type" => "authorization_code",
        "client_id" => client.id,
        "code" => code,
        "redirect_uri" => redirect_uri,
        "code_verifier" => code_verifier
      })
      |> Plug.Conn.fetch_query_params()

    {:token_success, %Boruta.Oauth.TokenResponse{access_token: access_token}} =
      Boruta.Oauth.token(token_conn, OauthCallbacks)

    auth_req =
      Comma.OauthIdp.AuthorizeRequests.create!(%{
        user_id: ctx.user["id"],
        client_id: client.id,
        redirect_uri: redirect_uri,
        scope: "openid",
        state: "st",
        nonce: "no",
        code_challenge: code_challenge,
        code_challenge_method: "S256"
      })

    assert {:ok, _} = Boruta.Oauth.Authorization.AccessToken.authorize(value: access_token)
    assert {:ok, _} = Comma.OauthIdp.ResourceOwners.get_by(sub: ctx.user["id"])

    challenge = call(:post, "/v1/comma/me/account-deletion/code", %{}, ctx.token) |> json()

    assert call(
             :post,
             "/v1/comma/me/account-deletion",
             %{"challenge_id" => challenge["challenge_id"], "code" => challenge["code"]},
             ctx.token
           ).status == 200

    assert {:error, _} = Boruta.Oauth.Authorization.AccessToken.authorize(value: access_token)
    assert {:error, _} = Comma.OauthIdp.ResourceOwners.get_by(sub: ctx.user["id"])
    refute Repo.get(Comma.OauthIdp.AuthorizeRequests.Request, auth_req.id)
  end

  test "retire_workspace_scope revokes group and tenant API keys and archives agents, while worker skips non-standard workspaces",
       ctx do
    if SystemsRuntime.Proc.whereis(SalixStore.S3.Fake),
      do: SalixStore.S3.Fake.reset(),
      else: start_supervised!(SalixStore.S3.Fake)

    prev_s3 = SystemsRuntime.get_env(:salix_store, :s3_backend)
    prev_salix_client = SystemsRuntime.get_env(:comma_core, :salix_client)
    SystemsRuntime.put_env(:salix_store, :s3_backend, SalixStore.S3.Fake)
    SystemsRuntime.put_env(:comma_core, :salix_client, CommaWeb.SalixClient)
    SalixAgent.TestSupport.configure_platform_models!()

    on_exit(fn ->
      SalixAgent.TestSupport.stop_all_agents()

      if is_nil(prev_s3),
        do: SystemsRuntime.delete_env(:salix_store, :s3_backend),
        else: SystemsRuntime.put_env(:salix_store, :s3_backend, prev_s3)

      if is_nil(prev_salix_client),
        do: SystemsRuntime.delete_env(:comma_core, :salix_client),
        else: SystemsRuntime.put_env(:comma_core, :salix_client, prev_salix_client)
    end)

    {:ok, %{"tenant_id" => tenant_id}} =
      Salix.Control.Tenants.create(%{"name" => "Personal Retire Test"})

    {:ok, %{"key" => tenant_key}} =
      Salix.Control.Tenants.create_api_key(tenant_id, %{"name" => "t"})

    assert {:ok, ^tenant_id, _} = Salix.Control.Tenants.validate_api_key(tenant_key)

    {:ok, %{"group_id" => group_id}} =
      Salix.Control.Groups.create(%{"name" => "Personal Group"}, tenant_id)

    {:ok, %{"key" => group_key}} =
      Salix.Control.GroupApiKeys.create(group_id, tenant_id, %{"name" => "k"}, "tenant_api")

    assert {:ok, _} = Salix.Control.GroupApiKeys.validate(group_key)

    {:ok, agent} =
      SalixAgent.Control.create(
        %{"group_id" => group_id, "name" => "retire-agent"},
        tenant_id
      )

    agent_id = agent["agent_id"]

    # Also create a hosted collaboration group under the same personal tenant
    # with a real ConversationServer conversation (regression test for B1:
    # `retire_collaboration_group` must leave the group record intact until
    # `SalixTenantErasure` drains its conversations).
    {:ok, %{"group_id" => collab_group_id}} =
      Salix.Control.Groups.create(%{"name" => "Hosted Collab", "hidden" => true}, tenant_id)

    {:ok, _collab_conv} =
      SalixIM.ConversationServer.create_group_conversation(collab_group_id, %{
        "kind" => "user_chat",
        "title" => "Collab Thread"
      })

    ws =
      Repo.insert!(
        Workspace.changeset(%Workspace{}, %{
          id: "wsp_retire_#{ctx.prefix}",
          owner_user_id: ctx.user["id"],
          salix_tenant_id: tenant_id,
          salix_group_id: group_id,
          group_generation: "gen",
          salix_router_agent_id: agent_id,
          salix_worker_agent_id: agent_id,
          billing_owner_id: "comma-ba-retire-#{ctx.prefix}",
          name: "Personal Retire",
          kind: "standard",
          status: "deleted"
        })
      )

    {:ok, %{"tenant_id" => guest_tenant_id}} =
      Salix.Control.Tenants.create(%{"name" => "Shared Guest Tenant"})

    {:ok, %{"key" => guest_tenant_key}} =
      Salix.Control.Tenants.create_api_key(guest_tenant_id, %{"name" => "guest-k"})

    guest_ws =
      Repo.insert!(
        Workspace.changeset(%Workspace{}, %{
          id: "wsp_guest_#{ctx.prefix}",
          owner_user_id: ctx.user["id"],
          salix_tenant_id: guest_tenant_id,
          salix_group_id: "grp_guest_never_retire_#{ctx.prefix}",
          group_generation: "gen",
          salix_router_agent_id: "router_guest_#{ctx.prefix}",
          billing_owner_id: "comma-ba-guest-#{ctx.prefix}",
          name: "Guest",
          kind: "guest",
          status: "deleted"
        })
      )

    op_id = "op_retire_scope_#{ctx.prefix}"

    Repo.insert!(
      ExternalOperation.changeset(%ExternalOperation{}, %{
        operation_id: op_id,
        operation_type: "account_deletion",
        owner_type: "user",
        owner_id: ctx.user["id"],
        external_idempotency_key: op_id,
        generation: 1,
        status: "pending",
        metadata: %{
          "workspace_ids" => [ws.id, guest_ws.id],
          "collaboration_groups" => [
            %{"salix_tenant_id" => tenant_id, "group_id" => collab_group_id}
          ]
        }
      })
    )

    assert {:ok, %ExternalOperation{status: "succeeded"}} =
             Comma.Workers.AccountDeletion.run(op_id)

    assert {:error, _} = Salix.Control.Tenants.validate_api_key(tenant_key)
    assert {:error, _} = Salix.Control.GroupApiKeys.validate(group_key)
    assert {:ok, %{"archived_at" => archived_at}} = SalixAgent.Control.get(agent_id)
    assert is_integer(archived_at)
    assert {:ok, ^guest_tenant_id, _} = Salix.Control.Tenants.validate_api_key(guest_tenant_key)
    # Collaboration group stays intact until SalixTenantErasure drains its conversations.
    assert {:ok, _} = Salix.Control.Groups.get(collab_group_id)

    # Enqueues bounded SalixTenantErasure for the deleted personal standard workspace only.
    erasure_jobs =
      Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == "Comma.Workers.SalixTenantErasure" and
              fragment("?->>'workspace_id'", j.args) in ^[ws.id, guest_ws.id]
        )
      )

    assert [%Oban.Job{args: %{"workspace_id" => ws_id, "pass" => "primary"} = args}] =
             erasure_jobs

    assert ws_id == ws.id
    assert args["tenant_id"] == tenant_id
    assert collab_group_id in args["group_ids"]

    # Running primary pass drains the collaboration conversation via ConversationServer,
    # deletes the collaboration group and tenant, and schedules delayed second_pass.
    drain =
      fn drain_fn, step ->
        case Comma.Workers.SalixTenantErasure.perform(%Oban.Job{args: args, attempt: step}) do
          :ok ->
            :ok

          {:snooze, _sec} when step < 15 ->
            settle_until(fn -> true end)
            drain_fn.(drain_fn, step + 1)

          other ->
            flunk("unexpected SalixTenantErasure result at step #{step}: #{inspect(other)}")
        end
      end

    assert :ok = drain.(drain, 1)

    assert [[0]] =
             SalixStore.Repo.query!(
               "SELECT count(*) FROM salix_conversations WHERE group_id = $1",
               [collab_group_id]
             ).rows

    assert {:error, :not_found} = Salix.Control.Groups.get(collab_group_id)

    assert Repo.exists?(
             from(j in Oban.Job,
               where:
                 j.worker == "Comma.Workers.SalixTenantErasure" and
                   fragment("?->>'tenant_id'", j.args) == ^tenant_id and
                   fragment("?->>'pass'", j.args) == "second_pass"
             )
           )

    assert {:error, :not_found} = Salix.Control.Tenants.get(tenant_id)
  end

  test "account deletion hard-deletes sessions, personal workspace child rows, pending avatars, and scrubs workspace, billing, and admin audit PII",
       ctx do
    now = SystemsClock.timestamp(:utc_datetime_usec)
    ws = ctx.workspace
    user_id = ctx.user["id"]

    # Seed legacy unmapped `comma_users.profile` JSONB to verify it is cleared.
    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE comma_users SET profile = $1 WHERE id = $2",
      [%{"bio" => "private legacy profile"}, user_id]
    )

    # Create a parent session + paired child session (`parent_session_id` RESTRICT)
    # and a notification target referencing the session.
    {:ok, parent_sess} = Accounts.create_session(user_id)

    {:ok, child_sess} =
      Accounts.create_session(user_id,
        auth_method: "raycast_pairing",
        parent_session_id: parent_sess["id"]
      )

    Repo.insert!(%Comma.Notifications.Target{
      auth_session_id: parent_sess["id"],
      kind: "device",
      token: String.duplicate("a", 64),
      environment: "production",
      bundle_id: "surf.comma.ios",
      workspace_id: ws.id,
      group_id: ws.salix_group_id,
      expires_at: DateTime.add(now, 3600, :second)
    })

    # Pending avatar (in addition to active avatars) must also be marked for cleanup.
    pending_avatar =
      Repo.insert!(%Comma.Accounts.UserAvatar{
        id: "avt_pending_#{ctx.prefix}",
        user_id: user_id,
        status: "pending",
        object_key: "avatars/pending-#{ctx.prefix}.png",
        content_type: "image/png",
        byte_size: 128,
        upload_token: "tok_#{ctx.prefix}",
        upload_deadline_at: DateTime.add(now, 600, :second)
      })

    # Scrubbed mutable PII fields on personal workspace.
    ws
    |> Ecto.Changeset.change(
      name: "Alice Private Workspace",
      vm: %{"provider" => "cloudflare"},
      wechat_connect_id: "wxc_#{ctx.prefix}",
      wechat_pending_connect_id: "wxc_pend_#{ctx.prefix}",
      router_notification_state: %{"latest_preview" => "private preview text", "total_count" => 1}
    )
    |> Repo.update!()

    # Personal workspace child rows.
    Repo.insert!(%Comma.LiveStatuses.Status{
      workspace_id: ws.id,
      group_id: ws.salix_group_id,
      live_key: "delivery-1",
      category: "delivery",
      status: "active",
      accent: "auto",
      title: "Private Order",
      started_at: now,
      stale_at: DateTime.add(now, 300, :second),
      expires_at: DateTime.add(now, 600, :second)
    })

    Repo.insert!(%Comma.RouterNotifications.MessagePosition{
      workspace_id: ws.id,
      seq: 1,
      message_id: "msg_1",
      ordinal: 1
    })

    Repo.insert!(%Comma.Stations.Station{
      id: Base.encode16(:crypto.hash(:sha256, ctx.prefix), case: :lower),
      workspace_id: ws.id,
      name: "My Laptop",
      enrolled_by: user_id,
      enrolled_at: now
    })

    Repo.insert!(%Comma.Data.PluginInstallation{
      workspace_id: ws.id,
      plugin_id: "github",
      connected_observed_at: now
    })

    Repo.insert!(%Comma.Data.DeviceSetupOffer{
      id: "dso_#{ctx.prefix}",
      workspace_id: ws.id,
      salix_group_id: ws.salix_group_id,
      short_id: "ABCD",
      name: "Laptop",
      model: "macOS",
      reporter_device_id: "dev_1",
      reporter_user_id: user_id,
      request_id: "req_1",
      status: "open",
      expires_at: DateTime.add(now, 600, :second)
    })

    # Swarm task requests: personal row deleted, team-domain row preserved.
    {:ok, org_uuid} = Ecto.UUID.load(:crypto.hash(:md5, "swarm-org-#{ctx.prefix}"))
    {:ok, project_uuid} = Ecto.UUID.load(:crypto.hash(:md5, "swarm-proj-#{ctx.prefix}"))
    {:ok, bft_uuid} = Ecto.UUID.load(:crypto.hash(:md5, "swarm-bft-#{ctx.prefix}"))
    {:ok, mem_uuid} = Ecto.UUID.load(:crypto.hash(:md5, "swarm-mem-#{ctx.prefix}"))
    {:ok, bind_uuid} = Ecto.UUID.load(:crypto.hash(:md5, "swarm-bind-#{ctx.prefix}"))

    Repo.insert!(%Comma.SwarmTaskRequests.Request{
      id: "str_personal_#{ctx.prefix}",
      requester_user_id: user_id,
      workspace_id: ws.id,
      sender_group_id: ws.salix_group_id,
      source_kind: "personal_link",
      personal_link_version: 1,
      client_request_id: "cr_p_#{ctx.prefix}",
      org_id: org_uuid,
      org_name: "Org",
      project_id: project_uuid,
      swarm_name: "Swarm",
      salix_group_id: ws.salix_group_id,
      bft_user_id: bft_uuid,
      membership_id: mem_uuid,
      title: "Personal Swarm",
      content: "Private",
      status: "pending"
    })

    Repo.insert!(%Comma.SwarmTaskRequests.Request{
      id: "str_team_#{ctx.prefix}",
      requester_user_id: user_id,
      workspace_id: ws.id,
      sender_group_id: ws.salix_group_id,
      source_kind: "team_binding",
      binding_id: bind_uuid,
      binding_version: 1,
      client_request_id: "cr_t_#{ctx.prefix}",
      org_id: org_uuid,
      org_name: "Org",
      project_id: project_uuid,
      swarm_name: "Swarm",
      salix_group_id: ws.salix_group_id,
      bft_user_id: bft_uuid,
      membership_id: mem_uuid,
      title: "Company Swarm",
      content: "Company work",
      status: "pending"
    })

    # Billing provider customer snapshot holds raw email/name before deletion.
    :ok = ensure_billing_account(ws)

    {:ok, _cust} =
      BillingCommerce.ProviderCustomers.bind_customer(%{
        repo: BillingCore.Repo,
        billing_account_id: ws.billing_owner_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: ws.id,
        provider: "stripe",
        provider_customer_id: "cus_del_#{ctx.prefix}",
        billing_email_snapshot: ctx.email,
        display_name_snapshot: "Person Private",
        source_type: "checkout"
      })

    # Admin audit event for `create_user` captured raw email in target_id and idempotency_key.
    audit_event =
      Repo.insert!(
        Comma.Admin.AuditEvent.changeset(%Comma.Admin.AuditEvent{}, %{
          actor_key: "ops",
          actor_type: "ops",
          action: "create_user",
          target_type: "user",
          target_id: ctx.email,
          reason: "Manual onboarding for #{ctx.email}",
          idempotency_key: "create-user:#{ctx.email}",
          request_fingerprint: :crypto.hash(:sha256, "fp-#{ctx.prefix}"),
          outcome: "succeeded",
          evidence: %{}
        })
      )

    # Execute immediate deletion directly and verify every cleanup & scrub.
    assert {:ok, %{operation_id: op_id}} = Comma.AccountDeletion.delete_now(user_id, now)
    assert op_id == "op_account_deletion_" <> user_id

    refute Repo.exists?(from(s in Comma.Accounts.AuthSession, where: s.user_id == ^user_id))
    refute Repo.get(Comma.Accounts.AuthSession, parent_sess["id"])
    refute Repo.get(Comma.Accounts.AuthSession, child_sess["id"])

    refute Repo.exists?(
             from(t in Comma.Notifications.Target, where: t.auth_session_id == ^parent_sess["id"])
           )

    refute Repo.exists?(
             from(m in WorkspaceMembership,
               where: m.user_id == ^user_id and m.workspace_id == ^ws.id
             )
           )

    assert Repo.get!(Comma.Accounts.UserAvatar, pending_avatar.id).status == "cleanup"

    scrubbed_ws = Repo.get!(Workspace, ws.id)
    assert scrubbed_ws.status == "deleted"
    assert is_nil(scrubbed_ws.name)
    assert is_nil(scrubbed_ws.vm)
    assert is_nil(scrubbed_ws.wechat_connect_id)
    assert is_nil(scrubbed_ws.wechat_pending_connect_id)
    assert scrubbed_ws.router_notification_state == %{}

    refute Repo.exists?(from(r in Comma.LiveStatuses.Status, where: r.workspace_id == ^ws.id))

    refute Repo.exists?(
             from(r in Comma.RouterNotifications.MessagePosition, where: r.workspace_id == ^ws.id)
           )

    refute Repo.exists?(from(r in Comma.Stations.Station, where: r.workspace_id == ^ws.id))

    refute Repo.exists?(from(r in Comma.Data.PluginInstallation, where: r.workspace_id == ^ws.id))

    refute Repo.exists?(from(r in Comma.Data.DeviceSetupOffer, where: r.workspace_id == ^ws.id))

    refute Repo.get(Comma.SwarmTaskRequests.Request, "str_personal_#{ctx.prefix}")
    assert Repo.get(Comma.SwarmTaskRequests.Request, "str_team_#{ctx.prefix}")

    assert [[provider_cid, nil, nil]] =
             Ecto.Adapters.SQL.query!(
               BillingCore.Repo,
               "SELECT provider_customer_id, billing_email_snapshot, display_name_snapshot FROM billing_provider_customers WHERE billing_account_id = $1",
               [ws.billing_owner_id]
             ).rows

    assert provider_cid == "cus_del_#{ctx.prefix}"

    scrubbed_audit = Repo.get!(Comma.Admin.AuditEvent, audit_event.id)
    assert scrubbed_audit.target_id == user_id
    assert scrubbed_audit.idempotency_key == "create-user:#{user_id}"
    assert scrubbed_audit.reason == "Manual onboarding for #{user_id}"
    refute scrubbed_audit.idempotency_key =~ ctx.email
    refute scrubbed_audit.reason =~ ctx.email

    assert [[%{} = scrubbed_profile]] =
             Ecto.Adapters.SQL.query!(
               Repo,
               "SELECT profile FROM comma_users WHERE id = $1",
               [user_id]
             ).rows

    assert scrubbed_profile == %{}
  end

  test "a human administrator immediately deletes an account through the audited command", ctx do
    {:ok, actor} = Accounts.create_user(%{"email" => "operator-#{ctx.prefix}@comma.surf"})
    {:ok, actor_session} = Accounts.create_session(actor["id"])

    admin_delete = fn target_id, key, confirmation ->
      Plug.Test.conn(
        :post,
        "/v1/comma/admin/users/#{target_id}/delete",
        Jason.encode!(%{
          "confirmation" => confirmation,
          "reason" => "Verified erasure request",
          "idempotency_key" => key
        })
      )
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Plug.Conn.put_req_header(
        "origin",
        SystemsRuntime.fetch_env!(:comma_web, :admin_cookie_origin)
      )
      |> Plug.Conn.put_req_header("x-comma-session-transport", "cookie")
      |> Plug.Conn.put_req_header("x-comma-session-lifecycle-version", "1")
      |> Plug.Conn.put_req_header("x-comma-expected-auth-session-id", actor_session["id"])
      |> Plug.Conn.put_req_header("cookie", "comma_session=" <> actor_session["token"])
      |> CommaWeb.Router.call(CommaWeb.Router.init([]))
    end

    # Wrong confirmation fails closed.
    assert admin_delete.(ctx.user["id"], "admin-del-bad-#{ctx.prefix}", "wrong-confirm").status ==
             400

    # Self-deletion is refused.
    self_del =
      admin_delete.(actor["id"], "admin-del-self-#{ctx.prefix}", "delete-user:#{actor["id"]}")

    assert self_del.status == 409
    assert json(self_del)["error"] == "cannot_delete_self"

    # Active renewing subscription blocks immediate admin deletion too.
    sub_id = subscribe!(ctx.workspace)

    sub_blocked =
      admin_delete.(
        ctx.user["id"],
        "admin-del-sub-#{ctx.prefix}",
        "delete-user:#{ctx.user["id"]}"
      )

    assert sub_blocked.status == 409
    assert json(sub_blocked)["error"] == "subscription_active"

    Ecto.Adapters.SQL.query!(
      BillingCore.Repo,
      "UPDATE billing_subscriptions SET source_metadata = source_metadata || '{\"cancel_at_period_end\": true}'::jsonb WHERE id = $1",
      [sub_id]
    )

    # Valid audited command executes deletion immediately without 7-day wait.
    ok_resp =
      admin_delete.(
        ctx.user["id"],
        "admin-del-ok-#{ctx.prefix}",
        "delete-user:#{ctx.user["id"]}"
      )

    assert ok_resp.status == 200
    body = json(ok_resp)
    assert body["deleted"] == true
    assert body["user"]["status"] == "deleted"
    assert body["operation_id"] == "op_account_deletion_" <> ctx.user["id"]
    assert Repo.get!(User, ctx.user["id"]).status == "deleted"
    assert Repo.get!(Workspace, ctx.workspace.id).status == "deleted"

    audit =
      Repo.one!(
        from(e in Comma.Admin.AuditEvent,
          where:
            e.action == "delete_user" and e.target_id == ^ctx.user["id"] and
              e.outcome == "succeeded"
        )
      )

    assert audit.actor_user_id == actor["id"]
  end

  test "SalixTenantErasure uses bounded backoff, allows >200 progressing snoozes, detects true stalls, and records terminal failure",
       ctx do
    alias Comma.Workers.SalixTenantErasure
    alias SalixStore.TenantPurgeQueue

    # Backoff must stay bounded at <= 300s even when snoozes inflate `attempt`.
    assert SalixTenantErasure.backoff(%Oban.Job{attempt: 500, meta: %{}}) == 15
    assert SalixTenantErasure.backoff(%Oban.Job{attempt: 500, meta: %{"error_count" => 0}}) == 15
    assert SalixTenantErasure.backoff(%Oban.Job{attempt: 500, meta: %{"error_count" => 1}}) == 30
    assert SalixTenantErasure.backoff(%Oban.Job{attempt: 500, meta: %{"error_count" => 4}}) == 240

    assert SalixTenantErasure.backoff(%Oban.Job{attempt: 500, meta: %{"error_count" => 10}}) ==
             300

    # Mark workspace deleted so worker executes against our stub Salix client.
    ws =
      Repo.update!(Ecto.Changeset.change(ctx.workspace, status: "deleted"))

    {:ok, %Oban.Job{} = job} = SalixTenantErasure.enqueue_for_workspace(ws)
    prev_client = SystemsRuntime.get_env(:comma_core, :salix_client)

    on_exit(fn ->
      if is_nil(prev_client),
        do: SystemsRuntime.delete_env(:comma_core, :salix_client),
        else: SystemsRuntime.put_env(:comma_core, :salix_client, prev_client)
    end)

    defmodule ProgressThenStallClient do
      def erase_tenant_step(_payload) do
        case Process.get(:erasure_stub_mode) do
          :progressing -> {:more, %{stage: :group_s3, prefix: "ctl/a/", deleted: 500}}
          :stalled -> {:more, %{stage: :conversations_draining, remaining: 3}}
        end
      end

      def record_tenant_erasure_failure(tenant_id, reason) do
        TenantPurgeQueue.mark_failed(tenant_id, reason)
      end
    end

    SystemsRuntime.put_env(:comma_core, :salix_client, ProgressThenStallClient)

    # Progressing steps with attempt > 200 keep snoozing (never falsely stalled).
    Process.put(:erasure_stub_mode, :progressing)

    assert {:snooze, 3} =
             SalixTenantErasure.perform(%Oban.Job{
               job
               | attempt: 250,
                 max_attempts: 275,
                 meta: %{"last_progress" => "stage=group_s3,prefix=ctl/a/", "stalled_steps" => 19}
             })

    refreshed = Repo.get!(Oban.Job, job.id)
    assert refreshed.meta["stalled_steps"] == 0
    assert refreshed.meta["error_count"] == 0

    # Consecutive identical zero-progress snapshots eventually error and, on the
    # final attempt, durably persist status="failed" + last_error in TenantPurgeQueue.
    Process.put(:erasure_stub_mode, :stalled)

    # First stalled snapshot records signature; next 19 identical snapshots snooze.
    assert {:snooze, 3} =
             SalixTenantErasure.perform(%Oban.Job{
               refreshed
               | attempt: 1,
                 max_attempts: 25
             })

    Enum.each(1..19, fn _ ->
      current = Repo.get!(Oban.Job, job.id)

      assert {:snooze, 3} =
               SalixTenantErasure.perform(%Oban.Job{current | attempt: 2, max_attempts: 25})
    end)

    # 20th consecutive zero-progress snapshot triggers stall error; simulate final attempt.
    current = Repo.get!(Oban.Job, job.id)

    assert {:error, "salix_tenant_erasure:stalled:" <> _} =
             SalixTenantErasure.perform(%Oban.Job{current | attempt: 25, max_attempts: 25})

    entry = TenantPurgeQueue.get(ws.salix_tenant_id)
    assert entry.status == "failed"
    assert entry.last_error =~ "salix_tenant_erasure:stalled:"
  end

  defp ensure_billing_account(workspace) do
    BillingCore.Accounts.ensure_account(%{
      billing_account_id: workspace.billing_owner_id,
      enforce_product_owner_identity: true,
      surface: "comma",
      product_owner_type: "workspace",
      product_owner_id: workspace.id
    })
  end

  defp subscribe!(workspace) do
    :ok = ensure_billing_account(workspace)

    now = SystemsClock.utc_now()
    unique = SystemsRuntime.Proc.unique_integer([:positive])
    package = "comma_deletion_#{unique}"

    {:ok, _} =
      BillingCommerce.create_package(%{code: package, surface: "comma", name: "Monthly"})

    {:ok, _} =
      BillingCommerce.create_package_version(%{
        package_code: package,
        version: "2026-06",
        surface: "comma",
        kind: "subscription",
        billing_period: "month",
        grant_credits: 700,
        grant_period: "current_period",
        currency: "usd",
        amount_minor: 2_000,
        usage_policy: %{},
        effective_at: ~U[2026-06-01 00:00:00Z],
        status: "active"
      })

    {:ok, _} =
      BillingCommerce.Subscriptions.create_subscription(%{
        billing_account_id: workspace.billing_owner_id,
        surface: "comma",
        product_owner_type: "workspace",
        product_owner_id: workspace.id,
        package_code: package,
        package_version: "2026-06",
        source_type: "stripe_subscription",
        source_id: "sub_deletion_#{unique}",
        source_event_id: "in_deletion_#{unique}",
        idempotency_key: "deletion_#{unique}",
        source_metadata: %{},
        periods: [%{cycle_key: "initial", valid_from: now, expires_at: DateTime.add(now, 86_400)}]
      })

    [[id]] =
      Ecto.Adapters.SQL.query!(
        BillingCore.Repo,
        "SELECT id FROM billing_subscriptions WHERE billing_account_id = $1",
        [workspace.billing_owner_id]
      ).rows

    id
  end

  defp insert_workspace!(user_id) do
    unique = SystemsRuntime.Proc.unique_integer([:positive])
    id = "wsp_deletion_#{unique}"

    workspace =
      Repo.insert!(
        Workspace.changeset(%Workspace{}, %{
          id: id,
          owner_user_id: user_id,
          salix_tenant_id: "ten_deletion_#{unique}",
          salix_group_id: "grp_deletion_#{unique}",
          group_generation: "generation",
          salix_router_agent_id: "router_deletion_#{unique}",
          salix_worker_agent_id: "worker_deletion_#{unique}",
          billing_owner_id: "comma-ba-#{id}",
          name: "Workspace",
          status: "active"
        })
      )

    Repo.insert!(
      WorkspaceMembership.changeset(%WorkspaceMembership{}, %{
        workspace_id: id,
        user_id: user_id,
        role: "owner",
        status: "active"
      })
    )

    workspace
  end

  defp call(method, path, attrs, token) do
    Plug.Test.conn(method, path, if(attrs, do: Jason.encode!(attrs), else: nil))
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> Plug.Conn.put_req_header("x-comma-session-transport", "bearer")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> token)
    |> CommaWeb.Router.call(CommaWeb.Router.init([]))
  end

  defp json(conn), do: Jason.decode!(conn.resp_body)
end
