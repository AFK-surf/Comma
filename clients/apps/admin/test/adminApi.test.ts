import { Cause, Deferred, Effect, Exit, Fiber, Layer, ManagedRuntime } from "effect";
import { describe, expect, it, vi } from "vitest";
import {
  AdminApi,
  AdminApiError,
  AdminApiLive,
  isAdminAccessDenied,
  type AdminApiShape,
} from "../src/adminApi";
import { AdminSession, type SessionLease } from "../src/adminSession";
import { fakeFetchLayer, flush, jsonResponse } from "./http";

describe("AdminApi", () => {
  it("uses the active SessionLifecycle transport for the paginated user query", async () => {
    const transport = sessionTransport();
    const fetchMock = vi.fn(async () =>
      jsonResponse({
        data: [
          {
            id: "usr_1",
            email: "person@example.com",
            name: "Person",
            status: "active",
            login_methods: [
              { method: "email_otp", email: "person@example.com" },
              { method: "ssh_public_key" },
              {
                method: "google",
                email_snapshot: "person@gmail.com",
                email_verified: true,
                linked_at: 1_784_880_000,
                last_authenticated_at: 1_784_880_500,
              },
            ],
          },
        ],
        has_more: true,
        next_cursor: "opaque-page-2",
      })
    );
    const api = createAdminApi({
      baseUrl: "https://salix.example/",
      fetch: fetchMock,
      sessionTransport: transport,
    });

    await expect(
      api.listUsers({
        cursor: "opaque-page-1",
        email: "person@example.com",
        limit: 50,
      })
    ).resolves.toMatchObject({
      data: [
        {
          login_methods: [
            { method: "email_otp" },
            { method: "ssh_public_key" },
            { method: "google", email_verified: true },
          ],
        },
      ],
      hasMore: true,
      nextCursor: "opaque-page-2",
    });

    expect(fetchMock).toHaveBeenCalledWith(
      "https://salix.example/v1/comma/admin/users?cursor=opaque-page-1&email=person%40example.com&limit=50",
      expect.objectContaining({
        credentials: "include",
        headers: expect.objectContaining({
          "x-comma-expected-auth-session-id": "11111111-1111-4111-8111-111111111111",
          "x-comma-session-lifecycle-version": "1",
          "x-comma-session-transport": "cookie",
        }),
        method: "GET",
      })
    );
  });

  it("uses a strict redacted projection for bounded audit-event pages", async () => {
    const fetchMock = vi.fn(async () =>
      jsonResponse({
        data: [
          {
            id: "audit_1",
            action: "update_user",
            outcome: "succeeded",
            actor: {
              type: "comma_user",
              user_id: "usr_admin",
              email: "owner@example.com",
            },
            target: { type: "user", id: "usr_target" },
            reason: "Approved account correction",
            error_code: null,
            created_at: 1_784_880_000,
            updated_at: 1_784_880_001,
          },
        ],
        has_more: true,
        next_cursor: "audit-page-2",
      })
    );
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });

    await expect(
      api.listAuditEvents({ cursor: "audit-page-1", limit: 50 })
    ).resolves.toMatchObject({
      data: [
        {
          action: "update_user",
          actor: { email: "owner@example.com" },
          target: { id: "usr_target" },
        },
      ],
      hasMore: true,
      nextCursor: "audit-page-2",
    });
    expect(fetchMock).toHaveBeenCalledWith(
      "https://salix.example/v1/comma/admin/audit-events?cursor=audit-page-1&limit=50",
      expect.objectContaining({ credentials: "include", method: "GET" })
    );

    const unsafeApi = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: vi.fn(async () =>
        jsonResponse({
          data: [
            {
              id: "audit_unsafe",
              action: "update_user",
              outcome: "succeeded",
              actor: {
                type: "comma_user",
                user_id: "usr_admin",
                email: "owner@example.com",
              },
              target: { type: "user", id: "usr_target" },
              reason: "Approved account correction",
              error_code: null,
              created_at: 1_784_880_000,
              updated_at: 1_784_880_001,
              request_fingerprint: "must-not-cross",
            },
          ],
          has_more: false,
          next_cursor: null,
        })
      ),
      sessionTransport: sessionTransport(),
    });

    await expect(unsafeApi.listAuditEvents()).rejects.toMatchObject({
      _tag: "AdminResponseError",
    });
  });

  it("loads each read-only Admin projection with bounded query parameters", async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
      const url = new URL(String(input));

      switch (url.pathname) {
        case "/v1/comma/admin/users/usr_1":
          return jsonResponse({ id: "usr_1", email: "owner@example.com" });
        case "/v1/comma/admin/users/usr_1/workspaces":
          return jsonResponse({
            workspace: {
              id: "workspace_1",
              name: "Owner Workspace",
              status: "ready",
              tenant_id: "tnt_1",
              group_id: "grp_1",
              billing_account_id: "billing_1",
              created_at: 1_784_880_000,
              updated_at: 1_784_880_500,
            },
            billing: {
              account_id: "billing_1",
              account_status: "active",
              current_credits: 1200,
              active_grants: [
                {
                  id: "grant_1",
                  package_code: "comma_monthly",
                  package_version: "v1",
                  remaining_credits: 1200,
                  valid_from: "2026-07-01T00:00:00Z",
                  expires_at: "2026-08-01T00:00:00Z",
                  source_type: "redeem_code",
                  source_id: "redemption_1",
                },
              ],
              has_more: false,
            },
          });
        case "/v1/comma/admin/billing/package-versions":
          return jsonResponse({
            data: [
              {
                id: "pkg_v1",
                package_code: "comma_monthly",
                package_name: "Comma Monthly",
                version: "v1",
                surface: "comma",
                kind: "subscription",
                grant_credits: 100,
                grant_period: "month",
                status: "active",
              },
            ],
          });
        case "/v1/comma/admin/billing/redeem-codes":
          return jsonResponse({
            data: [
              {
                id: "code_1",
                display_prefix: "COMMA-TEAM",
                package_code: "comma_monthly",
                package_version: "v1",
                status: "active",
              },
            ],
          });
        case "/v1/comma/admin/billing/redemptions":
          return jsonResponse({
            data: [
              {
                id: "redemption_1",
                redeem_code_id: "code_1",
                billing_account_id: "billing_1",
                status: "applied",
              },
            ],
          });
        default:
          return jsonResponse({ error: "not_found" }, 404);
      }
    });
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });

    await expect(api.getUser("usr_1")).resolves.toMatchObject({ id: "usr_1" });
    await expect(api.getUserWorkspaceBilling("usr_1")).resolves.toMatchObject({
      workspace: { id: "workspace_1" },
      billing: { current_credits: 1200 },
    });
    await expect(api.listPackageVersions()).resolves.toHaveLength(1);
    await expect(api.listWorkspaceCreditPackageVersions()).resolves.toHaveLength(1);
    await expect(api.listRedeemCodes({ limit: 100 })).resolves.toHaveLength(1);
    await expect(
      api.listRedemptions({ limit: 100, redeemCodeId: "code_1" })
    ).resolves.toHaveLength(1);

    expect(fetchMock.mock.calls.map(([input]) => String(input))).toEqual([
      "https://salix.example/v1/comma/admin/users/usr_1",
      "https://salix.example/v1/comma/admin/users/usr_1/workspaces",
      "https://salix.example/v1/comma/admin/billing/package-versions?surface=comma",
      "https://salix.example/v1/comma/admin/billing/package-versions?surface=comma&purpose=workspace_credit",
      "https://salix.example/v1/comma/admin/billing/redeem-codes?limit=100",
      "https://salix.example/v1/comma/admin/billing/redemptions?redeem_code_id=code_1&limit=100",
    ]);
  });

  it("rejects sensitive fields in the Workspace and Billing projection", async () => {
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: vi.fn(async () =>
        jsonResponse({
          workspace: {
            id: "workspace_1",
            name: "Owner Workspace",
            status: "ready",
            tenant_id: "tnt_1",
            group_id: "grp_1",
            billing_account_id: "billing_1",
            created_at: 1_784_880_000,
            updated_at: 1_784_880_500,
            router_agent_id: "must-not-cross",
          },
          billing: {
            account_id: "billing_1",
            account_status: "active",
            current_credits: 1200,
            active_grants: [],
            has_more: false,
          },
        })
      ),
      sessionTransport: sessionTransport(),
    });

    await expect(api.getUserWorkspaceBilling("workspace_1")).rejects.toMatchObject({
      _tag: "AdminResponseError",
    });
  });

  it("uses the audited OAuth client lifecycle contract without retaining secrets", async () => {
    const requests: Array<{
      body: Record<string, unknown>;
      method: string;
      path: string;
    }> = [];
    const client = {
      id: "oauth_sync",
      name: "Synchronicity",
      confidential: true,
      first_party: false,
      redirect_uris: ["https://sync.example.com/auth/callback/oidc"],
      disabled_at: null,
      created_at: "2026-09-03T08:00:00Z",
    };
    const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = new URL(String(input));
      const method = init?.method ?? "GET";
      const body = init?.body
        ? (JSON.parse(String(init.body)) as Record<string, unknown>)
        : {};
      requests.push({ body, method, path: url.pathname });

      switch (`${method} ${url.pathname}`) {
        case "GET /v1/comma/admin/oauth-clients":
          return jsonResponse({ data: [client] });
        case "POST /v1/comma/admin/oauth-clients":
          return jsonResponse({
            ...client,
            id: "oauth_created",
            name: body.name,
            confidential: body.confidential,
            first_party: body.first_party,
            redirect_uris: body.redirect_uris,
            ...(body.confidential ? { client_secret: "created-once" } : {}),
          });
        case "POST /v1/comma/admin/oauth-clients/oauth_sync/rotate-secret":
          return jsonResponse({ ...client, client_secret: "rotated-once" });
        case "POST /v1/comma/admin/oauth-clients/oauth_sync/disable":
          return jsonResponse({ ...client, disabled_at: "2026-09-03T09:00:00Z" });
        case "POST /v1/comma/admin/oauth-clients/oauth_sync/enable":
          return jsonResponse(client);
        default:
          return jsonResponse({ error: "not_found" }, 404);
      }
    });
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });
    const metadata = {
      confirmation: "confirmation",
      idempotencyKey: "oauth-command:12345678",
      reason: "Approved integration lifecycle change",
    };

    await expect(api.listOauthClients()).resolves.toEqual([client]);
    await expect(
      api.createOauthClient({
        ...metadata,
        confidential: true,
        firstParty: false,
        name: "Synchronicity",
        redirectUris: ["https://sync.example.com/auth/callback/oidc"],
      })
    ).resolves.toMatchObject({ client_secret: "created-once" });
    await expect(
      api.createOauthClient({
        ...metadata,
        confidential: false,
        firstParty: true,
        name: "Native Helper",
        redirectUris: ["myapp://auth/callback"],
      })
    ).resolves.toEqual({
      ...client,
      id: "oauth_created",
      name: "Native Helper",
      confidential: false,
      first_party: true,
      redirect_uris: ["myapp://auth/callback"],
    });
    await expect(
      api.rotateOauthClientSecret("oauth_sync", metadata)
    ).resolves.toMatchObject({ client_secret: "rotated-once" });
    await expect(api.disableOauthClient("oauth_sync", metadata)).resolves.toMatchObject(
      {
        disabled_at: "2026-09-03T09:00:00Z",
      }
    );
    await expect(api.enableOauthClient("oauth_sync", metadata)).resolves.toMatchObject({
      disabled_at: null,
    });

    expect(requests).toEqual([
      { body: {}, method: "GET", path: "/v1/comma/admin/oauth-clients" },
      {
        body: {
          confirmation: "confirmation",
          confidential: true,
          first_party: false,
          idempotency_key: "oauth-command:12345678",
          name: "Synchronicity",
          reason: "Approved integration lifecycle change",
          redirect_uris: ["https://sync.example.com/auth/callback/oidc"],
        },
        method: "POST",
        path: "/v1/comma/admin/oauth-clients",
      },
      {
        body: {
          confirmation: "confirmation",
          confidential: false,
          first_party: true,
          idempotency_key: "oauth-command:12345678",
          name: "Native Helper",
          reason: "Approved integration lifecycle change",
          redirect_uris: ["myapp://auth/callback"],
        },
        method: "POST",
        path: "/v1/comma/admin/oauth-clients",
      },
      {
        body: {
          confirmation: "confirmation",
          idempotency_key: "oauth-command:12345678",
          reason: "Approved integration lifecycle change",
        },
        method: "POST",
        path: "/v1/comma/admin/oauth-clients/oauth_sync/rotate-secret",
      },
      {
        body: {
          confirmation: "confirmation",
          idempotency_key: "oauth-command:12345678",
          reason: "Approved integration lifecycle change",
        },
        method: "POST",
        path: "/v1/comma/admin/oauth-clients/oauth_sync/disable",
      },
      {
        body: {
          confirmation: "confirmation",
          idempotency_key: "oauth-command:12345678",
          reason: "Approved integration lifecycle change",
        },
        method: "POST",
        path: "/v1/comma/admin/oauth-clients/oauth_sync/enable",
      },
    ]);
  });

  it("reads and updates safe Workspace agent-model assignments", async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = new URL(String(input));
      const body = init?.body ? JSON.parse(String(init.body)) : {};

      if (init?.method === "PUT") {
        return jsonResponse({
          agent_id: "agent_worker",
          scope: "tenant",
          role: "worker",
          source: "pinned",
          model: body.model.model,
          provider: "openai",
          reasoning_effort: "high",
          selection: {
            kind: "catalog",
            model: body.model.model,
            reasoning_effort: "high",
          },
        });
      }

      expect(url.pathname).toBe("/v1/comma/admin/users/usr_1/workspaces/agent-models");
      return jsonResponse({
        workspace_id: "workspace_1",
        agents: {
          router: {
            agent_id: "agent_router",
            scope: "platform",
            role: "router",
            source: "platform_default",
            model: "Comma Fast",
            provider: "comma",
            selection: { kind: "builtin" },
          },
          worker: {
            agent_id: "agent_worker",
            scope: "global",
            role: "worker",
            source: "pinned",
            model: "gpt-5.6-sol",
            provider: "openai",
            reasoning_effort: "high",
            selection: {
              kind: "catalog",
              model: "gpt-5.6-sol",
              reasoning_effort: "high",
            },
          },
        },
        workers: {
          items: [
            {
              agent_id: "agent_worker",
              role: "worker",
              model: "gpt-5.6-sol",
              provider: "openai",
              reasoning_effort: "high",
            },
          ],
          next_cursor: null,
        },
        platform_defaults: {
          router: null,
          worker: {
            name: "GPT-5.6 Sol",
            model: "gpt-5.6-sol",
            provider: "openai",
            scope: "global",
            reasoning_effort: "high",
          },
        },
      });
    });
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });

    await expect(api.getUserWorkspaceAgentModels("usr_1")).resolves.toMatchObject({
      workspace_id: "workspace_1",
      agents: {
        router: { model: "Comma Fast", source: "platform_default", scope: "platform" },
        worker: {
          model: "gpt-5.6-sol",
          reasoning_effort: "high",
          selection: { kind: "catalog", model: "gpt-5.6-sol" },
        },
      },
      workers: { items: [{ reasoning_effort: "high" }], next_cursor: null },
      platform_defaults: { worker: { name: "GPT-5.6 Sol" } },
    });

    await expect(
      api.updateUserWorkspaceAgentModel("usr_1", "worker", {
        confirmation: "workspace-agent-model:usr_1:worker:catalog:gpt-5.6-terra",
        idempotencyKey: "workspace-model:12345678",
        model: { kind: "catalog", model: "gpt-5.6-terra" },
        reason: "Use the approved lower-latency model",
      })
    ).resolves.toMatchObject({
      role: "worker",
      scope: "tenant",
      model: "gpt-5.6-terra",
      reasoning_effort: "high",
    });

    expect(fetchMock).toHaveBeenLastCalledWith(
      "https://salix.example/v1/comma/admin/users/usr_1/workspaces/agent-models/worker",
      expect.objectContaining({
        body: JSON.stringify({
          confirmation: "workspace-agent-model:usr_1:worker:catalog:gpt-5.6-terra",
          idempotency_key: "workspace-model:12345678",
          reason: "Use the approved lower-latency model",
          model: { kind: "catalog", model: "gpt-5.6-terra" },
        }),
        credentials: "include",
        method: "PUT",
      })
    );
  });

  it("strips undeclared fields from the Workspace agent-model projection", async () => {
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: vi.fn(async () =>
        jsonResponse({
          workspace_id: "workspace_1",
          extra_metadata: { version: 2 },
          agents: {
            extra_role: {},
            router: {
              agent_id: "agent_router",
              role: "router",
              model: "gpt-5.6-luna",
              provider: "openai",
              provider_config: { api_key: "must-not-cross" },
            },
            worker: {
              agent_id: "agent_worker",
              role: "worker",
              model: "gpt-5.6-luna",
              provider: "openai",
            },
          },
        })
      ),
      sessionTransport: sessionTransport(),
    });

    const models = await api.getUserWorkspaceAgentModels("usr_1");
    expect(models.workspace_id).toBe("workspace_1");
    expect(models.agents.router.model).toBe("gpt-5.6-luna");
    expect(models).not.toHaveProperty("extra_metadata");
    expect(models.agents).not.toHaveProperty("extra_role");
    expect(models.agents.router).not.toHaveProperty("provider_config");
  });

  it("reads agents whose model the product's model policy sets", async () => {
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: vi.fn(async () =>
        jsonResponse({
          workspace_id: "workspace_1",
          agents: {
            router: {
              agent_id: "agent_router",
              role: "router",
              source: "org_policy",
              model: "gpt-5.6-luna",
              provider: "openai",
              selection: { kind: "builtin" },
            },
            worker: {
              agent_id: "agent_worker",
              role: "worker",
              source: "org_policy",
              model: "gpt-5.6-terra",
              provider: "openai",
              selection: { kind: "catalog", model: "gpt-5.6-terra" },
            },
          },
        })
      ),
      sessionTransport: sessionTransport(),
    });

    await expect(api.getUserWorkspaceAgentModels("usr_1")).resolves.toMatchObject({
      agents: {
        router: { source: "org_policy", model: "gpt-5.6-luna" },
        worker: { source: "org_policy", model: "gpt-5.6-terra" },
      },
    });
  });

  it("sends named write commands with lifecycle headers and server contract fields", async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = new URL(String(input));
      const body = init?.body ? JSON.parse(String(init.body)) : {};

      switch (`${init?.method} ${url.pathname}`) {
        case "POST /v1/comma/admin/users":
          return jsonResponse({
            id: "usr_created",
            email: body.email,
            status: "active",
            admin_access: {
              allowed: true,
              decision: "allow",
              source: "explicit_allow",
            },
          });
        case "POST /v1/comma/admin/users/usr_created/support-sessions":
          return jsonResponse({
            id: "session_created",
            token: "comma_sess_one_time",
            expires_at: 4_102_444_800,
            restricted: true,
            interaction_budget_remaining: body.budget,
            tool_allowlist: body.tool_allowlist,
          });
        case "POST /v1/comma/admin/billing/redeem-codes":
          return jsonResponse({
            admin_command_id: "must-not-reach-browser-projection",
            id: "code_created",
            code: "COMMA-ONE-TIME",
            display_prefix: "COMMA-ONE",
            package_code: body.package_code,
            package_version: body.package_version,
            status: "active",
          });
        case "POST /v1/comma/admin/billing/redeem-codes/apply":
          return jsonResponse({
            idempotent: false,
            redemption: {
              id: "redemption_created",
              redeem_code_id: body.id,
              billing_account_id: body.billing_account_id,
              status: "applied",
            },
          });
        case "POST /v1/comma/admin/users/usr_created/workspace-credits":
          return jsonResponse({
            manual_grant: {
              id: "manual_grant_created",
              billing_account_id: "billing_1",
              package_code: body.package_code,
              package_version: body.package_version,
              source_type: "manual_adjustment",
              source_id: "comma_admin:workspace_1",
              source_event_id: "audit_1",
              operator_snapshot: {
                id: "usr_admin",
                type: "comma_admin_user",
                reason: body.reason,
              },
              valid_from: "2026-07-28T08:00:00Z",
              expires_at: body.expires_at,
              credit_grant_id: "grant_1",
              status: "issued",
            },
            grant: {
              id: "grant_1",
              billing_account_id: "billing_1",
              remaining_credits: 4_000_000,
              valid_from: "2026-07-28T08:00:00Z",
              expires_at: body.expires_at,
              status: "active",
            },
            idempotent: false,
          });
        default:
          return jsonResponse({ error: "not_found" }, 404);
      }
    });
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });

    await api.createUser({
      adminAccess: "allow",
      confirmation: "create-user:person@example.com",
      email: "person@example.com",
      idempotencyKey: "create-user:12345678",
      name: "Person",
      reason: "Create an approved account",
    });
    await api.createSupportSession("usr_created", {
      budget: 5,
      confirmation: "support-session:usr_created",
      expiresInSeconds: 900,
      idempotencyKey: "support-session:12345678",
      reason: "Investigate an account issue",
      toolAllowlist: ["echo"],
    });
    const creation = await api.createRedeemCode({
      confirmation: "create-redeem-code:comma_monthly:v1",
      idempotencyKey: "create-code:12345678",
      maxRedemptions: 10,
      packageCode: "comma_monthly",
      packageVersion: "v1",
      perAccountLimit: 1,
      reason: "Issue approved support credit",
    });
    expect(creation).toMatchObject({
      kind: "created",
      record: {
        code: "COMMA-ONE-TIME",
        id: "code_created",
      },
    });
    expect(creation.record).not.toHaveProperty("admin_command_id");
    await api.applyRedeemCode({
      billingAccountId: "billing_1",
      codeId: "code_created",
      confirmation: "apply-redeem-code:billing_1",
      idempotencyKey: "apply-code:12345678",
      productOwnerId: "workspace_1",
      productOwnerType: "workspace",
      reason: "Apply approved support credit",
    });
    await api.issueUserWorkspaceCredits("usr_created", {
      confirmation: "issue-workspace-credits:workspace_1:comma_support:2026-07",
      expiresAt: "2099-08-01T00:00:00Z",
      idempotencyKey: "issue-credits:12345678",
      packageCode: "comma_support",
      packageVersion: "2026-07",
      reason: "Issue approved support credit",
    });

    const requests = fetchMock.mock.calls.map(([input, init]) => ({
      body: JSON.parse(String(init?.body)),
      headers: init?.headers,
      method: init?.method,
      url: String(input),
    }));

    expect(requests).toMatchObject([
      {
        body: {
          admin_access: "allow",
          confirmation: "create-user:person@example.com",
          email: "person@example.com",
          idempotency_key: "create-user:12345678",
          name: "Person",
          reason: "Create an approved account",
        },
        method: "POST",
      },
      {
        body: {
          budget: 5,
          confirmation: "support-session:usr_created",
          expires_in_seconds: 900,
          idempotency_key: "support-session:12345678",
          reason: "Investigate an account issue",
          tool_allowlist: ["echo"],
        },
        method: "POST",
      },
      {
        body: {
          confirmation: "create-redeem-code:comma_monthly:v1",
          idempotency_key: "create-code:12345678",
          max_redemptions: 10,
          package_code: "comma_monthly",
          package_version: "v1",
          per_account_limit: 1,
          reason: "Issue approved support credit",
        },
        method: "POST",
      },
      {
        body: {
          billing_account_id: "billing_1",
          confirmation: "apply-redeem-code:billing_1",
          id: "code_created",
          idempotency_key: "apply-code:12345678",
          product_owner_id: "workspace_1",
          product_owner_type: "workspace",
          reason: "Apply approved support credit",
        },
        method: "POST",
      },
      {
        body: {
          confirmation: "issue-workspace-credits:workspace_1:comma_support:2026-07",
          expires_at: "2099-08-01T00:00:00Z",
          idempotency_key: "issue-credits:12345678",
          package_code: "comma_support",
          package_version: "2026-07",
          reason: "Issue approved support credit",
        },
        method: "POST",
      },
    ]);

    expect(Object.keys(requests[2]!.body).toSorted()).toEqual(
      [
        "confirmation",
        "idempotency_key",
        "max_redemptions",
        "package_code",
        "package_version",
        "per_account_limit",
        "reason",
      ].toSorted()
    );
    expect(Object.keys(requests[3]!.body).toSorted()).toEqual(
      [
        "billing_account_id",
        "confirmation",
        "id",
        "idempotency_key",
        "product_owner_id",
        "product_owner_type",
        "reason",
      ].toSorted()
    );
    expect(Object.keys(requests[4]!.body).toSorted()).toEqual(
      [
        "confirmation",
        "expires_at",
        "idempotency_key",
        "package_code",
        "package_version",
        "reason",
      ].toSorted()
    );

    for (const request of requests) {
      expect(request.headers).toMatchObject({
        "content-type": "application/json",
        "x-comma-session-transport": "cookie",
      });
    }
  });

  it("classifies recovered redeem-code responses without exposing a copyable secret", async () => {
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: vi.fn(async () =>
        jsonResponse({
          id: "code_recovered",
          display_prefix: "COMMA-RECO",
          package_code: "comma_monthly",
          package_version: "v1",
          status: "active",
        })
      ),
      sessionTransport: sessionTransport(),
    });

    await expect(
      api.createRedeemCode({
        confirmation: "create-redeem-code:comma_monthly:v1",
        idempotencyKey: "create-code:recovered",
        packageCode: "comma_monthly",
        packageVersion: "v1",
        reason: "Recover an earlier command",
      })
    ).resolves.toEqual({
      kind: "recovered_redacted",
      record: {
        id: "code_recovered",
        display_prefix: "COMMA-RECO",
        package_code: "comma_monthly",
        package_version: "v1",
        status: "active",
      },
    });
  });

  it("uses a strict safe Session projection and sends audited revoke contracts", async () => {
    const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = new URL(String(input));

      if (init?.method === "GET") {
        return jsonResponse({
          data: [
            {
              id: "session_1",
              auth_method: "google",
              session_source: "user_login",
              authenticated_at: 1_784_880_000,
              expires_at: 4_102_444_800,
              last_seen_at: 1_784_880_500,
              revoked_at: null,
              client_kind: "web",
              device_label: "Web on macOS",
              restricted: false,
            },
          ],
          has_more: true,
          next_cursor: "session-page-2",
        });
      }

      if (url.pathname.endsWith("/revoke-all")) {
        return jsonResponse({ revoked_count: 1 });
      }

      return jsonResponse({ revoked: true, session_id: "session_1" });
    });
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });

    await expect(
      api.listUserSessions("usr_1", {
        cursor: "session-page-1",
        limit: 50,
      })
    ).resolves.toMatchObject({
      data: [
        {
          id: "session_1",
          auth_method: "google",
          client_kind: "web",
          device_label: "Web on macOS",
        },
      ],
      hasMore: true,
      nextCursor: "session-page-2",
    });

    const metadata = {
      confirmation: "revoke-session:session_1",
      idempotencyKey: "revoke-session:12345678",
      reason: "End a stale browser Session",
    };
    await api.revokeUserSession("usr_1", "session_1", metadata);
    await api.revokeAllUserSessions("usr_1", {
      confirmation: "revoke-all-sessions:usr_1",
      idempotencyKey: "revoke-all-sessions:12345678",
      reason: "End every remaining Session",
    });

    expect(fetchMock.mock.calls.map(([input]) => String(input))).toEqual([
      "https://salix.example/v1/comma/admin/users/usr_1/sessions?cursor=session-page-1&limit=50",
      "https://salix.example/v1/comma/admin/users/usr_1/sessions/session_1/revoke",
      "https://salix.example/v1/comma/admin/users/usr_1/sessions/revoke-all",
    ]);
    expect(JSON.parse(String(fetchMock.mock.calls[1]?.[1]?.body))).toEqual({
      confirmation: "revoke-session:session_1",
      idempotency_key: "revoke-session:12345678",
      reason: "End a stale browser Session",
    });
    expect(JSON.parse(String(fetchMock.mock.calls[2]?.[1]?.body))).toEqual({
      confirmation: "revoke-all-sessions:usr_1",
      idempotency_key: "revoke-all-sessions:12345678",
      reason: "End every remaining Session",
    });

    const unsafeApi = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: vi.fn(async () =>
        jsonResponse({
          data: [
            {
              id: "session_1",
              auth_method: "email_otp",
              session_source: "user_login",
              authenticated_at: 1,
              expires_at: 2,
              last_seen_at: 1,
              revoked_at: null,
              client_kind: "web",
              device_label: "Web browser",
              restricted: false,
              token: "comma_sess_must_not_cross",
            },
          ],
          has_more: false,
          next_cursor: null,
        })
      ),
      sessionTransport: sessionTransport(),
    });

    await expect(unsafeApi.listUserSessions("usr_1")).rejects.toMatchObject({
      _tag: "AdminResponseError",
    });
  });

  it("reports only SessionLifecycle rejections and leaves authorization to the UI", async () => {
    const reportSessionRejection = vi.fn();
    const responses = [
      jsonResponse({ error: "unauthorized" }, 401),
      jsonResponse({ error: "session_changed" }, 409),
      jsonResponse({ error: "forbidden" }, 403),
      jsonResponse({ error: "other_conflict" }, 409),
    ];
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: vi.fn(async () => responses.shift()!),
      sessionTransport: sessionTransport(reportSessionRejection),
    });

    for (const status of [401, 409, 403, 409]) {
      await expect(api.listUsers()).rejects.toEqual(
        expect.objectContaining<Partial<AdminApiError>>({ status })
      );
    }

    expect(reportSessionRejection.mock.calls).toEqual([[401], [409]]);
  });

  it("treats only the explicit operator-access 403 as a global denial", () => {
    expect(isAdminAccessDenied(refusal(403, "forbidden", "forbidden"))).toBe(true);
    expect(isAdminAccessDenied(refusal(403, "disabled", "disabled"))).toBe(false);
    expect(isAdminAccessDenied(refusal(403, "workspace mismatch", "forbidden"))).toBe(
      true
    );
    expect(isAdminAccessDenied(refusal(400, "forbidden", "forbidden"))).toBe(false);
    expect(isAdminAccessDenied(new Error("forbidden"))).toBe(false);
  });

  it("stops a request when its view leaves or its Session lease ends", async () => {
    const signals: AbortSignal[] = [];
    const fetchMock = vi.fn(
      async (_input: RequestInfo | URL, init?: RequestInit) =>
        await new Promise<Response>((_resolve, reject) => {
          const signal = init?.signal;
          if (signal) signals.push(signal);
          signal?.addEventListener("abort", () => reject(signal.reason), {
            once: true,
          });
        })
    );
    const lease = makeLease();
    const harness = adminApiHarness({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      lease,
    });

    // The view leaves: its request is interrupted, which aborts the fetch.
    const viewRequest = harness.fork((api) => api.listUsers());
    await harness.settle();
    expect(signals).toHaveLength(1);
    await harness.interrupt(viewRequest);
    expect(signals[0]?.aborted).toBe(true);

    // The lease ends (signed out, refused, or replaced): the request fails for its Session.
    const sessionRequest = harness.run((api) => api.listUsers());
    await harness.settle();
    expect(signals).toHaveLength(2);
    Effect.runSync(Deferred.succeed(lease.closed, undefined));
    await expect(sessionRequest).rejects.toMatchObject({ _tag: "AdminSessionClosed" });
    expect(signals[1]?.aborted).toBe(true);

    // No request starts for an ended lease.
    await expect(harness.run((api) => api.listUsers())).rejects.toMatchObject({
      _tag: "AdminSessionClosed",
    });
    expect(fetchMock).toHaveBeenCalledTimes(2);
  });

  it("binds Agent VMM intent to tenant, target, revision, and audited metadata", async () => {
    const fetchMock = vi.fn(async (_input: RequestInfo | URL, _init?: RequestInit) =>
      jsonResponse(
        {
          accepted: true,
          action: "disable_agent_vmm_registration",
          target: "registration:registration-1",
          result_revision: 8,
        },
        202
      )
    );
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });

    await expect(
      api.executeAgentVmmCommand(
        "tenant-a",
        "disable_agent_vmm_registration",
        "registration-1",
        7,
        {
          confirmation: "disable_agent_vmm_registration:registration-1:7",
          idempotencyKey: "agent-vmm-command-key",
          reason: "Drain this Host before maintenance",
        }
      )
    ).resolves.toMatchObject({ accepted: true, result_revision: 8 });

    const [, request] = fetchMock.mock.calls[0]!;
    expect(request).toMatchObject({ credentials: "include", method: "POST" });
    expect(JSON.parse(String(request?.body))).toEqual({
      confirmation: "disable_agent_vmm_registration:registration-1:7",
      expected_revision: 7,
      idempotency_key: "agent-vmm-command-key",
      reason: "Drain this Host before maintenance",
      tenant_id: "tenant-a",
    });
    expect(String(request?.body)).not.toContain("admin_command_id");
  });

  it("fails closed when a successful response does not match the Admin schema", async () => {
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: vi.fn(async () =>
        jsonResponse({
          data: [],
          has_more: "yes",
          next_cursor: null,
        })
      ),
      sessionTransport: sessionTransport(),
    });

    await expect(api.listUsers()).rejects.toMatchObject({
      _tag: "AdminResponseError",
    });
  });

  it("reads every page of CMFT Swarms and pools so the 51st is reachable", async () => {
    const requested: string[] = [];
    const fetchMock = vi.fn(async (input: string) => {
      const url = new URL(input);
      requested.push(`${url.pathname}?${url.searchParams.toString()}`);
      const offset = Number(url.searchParams.get("offset"));
      const first = offset === 0;
      const page = {
        total: 51,
        limit: 50,
        offset,
        has_more: first,
      };
      if (url.pathname === "/v1/comma/admin/cmft/projects") {
        // The second page repeats the first page's last Swarm, as a shifted boundary would.
        return jsonResponse({
          ...page,
          projects: first
            ? cmftRange(1, 50).map(cmftPageProject)
            : [cmftPageProject(50), cmftPageProject(51)],
        });
      }
      return jsonResponse({
        ...page,
        pools: first ? cmftRange(1, 50).map(cmftPagePool) : [cmftPagePool(51)],
      });
    });
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });

    const projects = await api.listCmftProjects();
    expect(projects).toHaveLength(51);
    expect(projects.at(-1)?.project_id).toBe("prj_51");
    const { pools } = await api.listCmftPools();
    expect(pools.map((item) => item.id)).toEqual(
      cmftRange(1, 51).map((n) => `pool_${n}`)
    );
    expect(requested).toEqual([
      "/v1/comma/admin/cmft/projects?limit=100&offset=0",
      "/v1/comma/admin/cmft/projects?limit=100&offset=50",
      "/v1/comma/admin/cmft/pools?limit=100&offset=0",
      "/v1/comma/admin/cmft/pools?limit=100&offset=50",
    ]);
  });

  it("stops reading CMFT pages after 20 when the server never ends the list", async () => {
    const fetchMock = vi.fn(async (input: string) => {
      const offset = Number(new URL(input).searchParams.get("offset"));
      return jsonResponse({
        has_more: true,
        pools: [{ id: `pool_${offset}`, name: "Pool", provider: "anthropic" }],
      });
    });
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });

    const { pools } = await api.listCmftPools();
    expect(pools).toHaveLength(20);
    expect(fetchMock).toHaveBeenCalledTimes(20);
  });

  it("calls the CMFT workspace endpoints with their exact confirmations", async () => {
    const boundWorkspace = {
      device_id: "dev_1",
      mode: "full",
      connected: true,
      cmft_v2: true,
      session_scoped_mcp: true,
      name: "Design Studio",
      ready: true,
    };
    const project = {
      project_id: "prj_1",
      project_name: "Design Swarm",
      org_id: "org_1",
      org_name: "Acme Engineering",
      execution_mode: "cloud",
      eligible_station_ids: [],
      ready_for_cmft: true,
      cmft_workspace: boundWorkspace,
      sandboxes: [],
    };
    const requests: Array<{ method: string; path: string; body: unknown }> = [];
    const fetchMock = vi.fn(async (input: string, init?: RequestInit) => {
      const method = init?.method ?? "GET";
      const path = new URL(input).pathname;
      requests.push({
        body:
          typeof init?.body === "string"
            ? (JSON.parse(init.body) as unknown)
            : undefined,
        method,
        path,
      });
      if (path.endsWith("/workspaces")) {
        return jsonResponse({
          project_id: "prj_1",
          execution_mode: "cloud",
          ready_for_cmft: true,
          bound: boundWorkspace,
          workspaces: [
            {
              id: "dev_1",
              name: "Design Studio",
              workspace_id: "ws_1",
              connected: true,
              connected_at: "2026-12-01T01:00:00Z",
              task_models: {},
              workspace: {
                name: "Design Studio",
                emoji: null,
                station: "studio-mac",
                station_count: 1,
              },
              cmft_v2: true,
              bound: true,
            },
          ],
        });
      }
      if (path.endsWith("/connect_line")) {
        return jsonResponse({ command: "comma https://salix.example cmt_token" }, 201);
      }
      return jsonResponse(project);
    });
    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });
    const cmd = { idempotencyKey: "cmft:test:ws", reason: "Ops change" };

    const list = await api.listCmftWorkspaces("prj_1");
    expect(list.workspaces[0]).toMatchObject({
      id: "dev_1",
      bound: true,
      cmft_v2: true,
    });
    expect(await api.createCmftWorkspaceConnectLine("prj_1", cmd)).toBe(
      "comma https://salix.example cmt_token"
    );
    const bound = await api.bindCmftWorkspace(
      "prj_1",
      { deviceId: "dev_1", mode: "workers_only" },
      cmd
    );
    expect(bound.cmft_workspace?.ready).toBe(true);
    await api.setCmftWorkspaceMode("prj_1", "full", cmd);
    await api.unbindCmftWorkspace("prj_1", cmd);

    const root = "/v1/comma/admin/cmft/projects/prj_1";
    expect(requests.map((r) => `${r.method} ${r.path}`)).toEqual([
      `GET ${root}/workspaces`,
      `POST ${root}/workspaces/connect_line`,
      `PUT ${root}/workspace`,
      `PUT ${root}/workspace/mode`,
      `DELETE ${root}/workspace`,
    ]);
    const envelope = { idempotency_key: "cmft:test:ws", reason: "Ops change" };
    expect(requests.slice(1).map((r) => r.body)).toEqual([
      { ...envelope, confirmation: "cmft-create-workspace-connect-line:prj_1" },
      {
        ...envelope,
        confirmation: "cmft-bind-workspace:prj_1",
        device_id: "dev_1",
        mode: "workers_only",
      },
      { ...envelope, confirmation: "cmft-set-workspace-mode:prj_1", mode: "full" },
      { ...envelope, confirmation: "cmft-unbind-workspace:prj_1" },
    ]);
  });

  it("calls the CMFT project, sandbox, pool, and account endpoints with an audit envelope", async () => {
    const sampleSandbox = {
      id: "sbx_1",
      org_id: "org_1",
      project_id: "prj_1",
      salix_group_id: "grp_1",
      sandbox_name: "cmft-core-1a2b",
      image: "ghcr.io/example/cmft:latest",
      size: "standard",
      state: "running",
      desired_state: "running",
      station_id: "st_1",
      station_online: true,
      enabled_accounts_count: 1,
      eligible: true,
      profile_revision: 3,
      applied_profile_revision: 3,
      profile_sync_error: null,
      last_l4es_state: "running",
      last_error: null,
      last_synced_at: "2026-12-01T02:00:00Z",
      created_at: "2026-12-01T01:00:00Z",
      updated_at: "2026-12-01T02:00:00Z",
    };
    const sampleProject = {
      project_id: "prj_1",
      project_name: "Core Swarm",
      project_slug: "core",
      org_id: "org_1",
      org_name: "Acme Corp",
      org_slug: "acme",
      salix_tenant_id: "ten_1",
      salix_group_id: "grp_1",
      execution_mode: "cmft",
      cmft_config: {},
      mcp_revision: 2,
      eligible_station_ids: ["st_1"],
      ready_for_cmft: true,
      sandboxes: [sampleSandbox],
    };
    const sampleAccount = {
      id: "acct_1",
      pool_id: "pool_1",
      sandbox_id: "sbx_1",
      sandbox_name: "cmft-core-1a2b",
      project_id: "prj_1",
      station_id: "st_1",
      label: "team1@example.com",
      provider: "anthropic",
      auth_kind: "oauth_token",
      credential_fingerprint: "9f2a",
      enabled: true,
      quota: { state: "ok", windows: [{ label: "5 hours", usedPercent: 40 }] },
      last_error: null,
      rate_limit_until_ms: null,
      last_reported_at: "2026-12-01T02:00:00Z",
      metadata: {},
      created_at: "2026-12-01T01:00:00Z",
      updated_at: "2026-12-01T02:00:00Z",
    };
    const samplePool = {
      id: "pool_1",
      name: "Claude Max Pool",
      provider: "anthropic",
      description: null,
      metadata: {},
      created_at: "2026-12-01T01:00:00Z",
      updated_at: "2026-12-01T02:00:00Z",
    };

    const requests: Array<{ method: string; url: string; body: unknown }> = [];
    const fetchMock = vi.fn(async (input: string, init?: RequestInit) => {
      const method = init?.method ?? "GET";
      const body =
        typeof init?.body === "string" ? (JSON.parse(init.body) as unknown) : undefined;
      requests.push({ body, method, url: input });
      const path = new URL(input).pathname;

      if (path === "/v1/comma/admin/cmft/projects") {
        return jsonResponse({ projects: [sampleProject] });
      }
      if (path.startsWith("/v1/comma/admin/cmft/projects/prj_1/sandboxes")) {
        return jsonResponse(sampleSandbox, 201);
      }
      if (path.startsWith("/v1/comma/admin/cmft/projects/prj_1")) {
        return jsonResponse(sampleProject);
      }
      if (path.startsWith("/v1/comma/admin/cmft/sandboxes/")) {
        return jsonResponse(sampleSandbox);
      }
      if (path === "/v1/comma/admin/cmft/pools" && method === "GET") {
        return jsonResponse({
          pools: [
            {
              ...samplePool,
              accounts: [
                sampleAccount,
                { ...sampleAccount, id: "acct_2", quota: {} },
                {
                  ...sampleAccount,
                  id: "acct_3",
                  quota: { windows: [{ used_pct: 5 }] },
                },
              ],
              account_count: 3,
              assigned_count: 3,
            },
          ],
        });
      }
      if (path === "/v1/comma/admin/cmft/pools") {
        return jsonResponse(samplePool, 201);
      }
      if (path === "/v1/comma/admin/cmft/pools/pool_1/accounts") {
        return jsonResponse(sampleAccount, 201);
      }
      if (path.endsWith("/refresh")) {
        return jsonResponse({
          account_id: "acct_1",
          station_id: "st_1",
          requested: true,
        });
      }
      if (method === "DELETE") {
        return jsonResponse({ ok: true });
      }
      if (path.startsWith("/v1/comma/admin/cmft/accounts/acct_1")) {
        return jsonResponse(sampleAccount);
      }
      return jsonResponse({ error: "unexpected" }, 404);
    });

    const api = createAdminApi({
      baseUrl: "https://salix.example",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });
    const cmd = { idempotencyKey: "cmft:test:0001", reason: "Ops change" };

    const projects = await api.listCmftProjects({ orgId: "org_1" });
    expect(projects[0]?.sandboxes[0]?.eligible).toBe(true);
    await api.getCmftProject("prj_1");
    await api.setCmftProjectMode("prj_1", { executionMode: "cmft", force: true }, cmd);
    await api.createCmftSandbox("prj_1", { size: "large" }, cmd);
    await api.controlCmftSandbox("sbx_1", "restart", cmd);
    await api.deleteCmftSandbox("sbx_1", cmd);

    const { accounts, pools } = await api.listCmftPools();
    expect(pools).toEqual([
      expect.objectContaining({ id: "pool_1", account_count: 3 }),
    ]);
    expect(pools[0]).not.toHaveProperty("accounts");
    // A report the client cannot read, or an empty one, shows as "not checked" rather than failing the list.
    expect(accounts.map((account) => account.quota?.windows?.[0]?.usedPercent)).toEqual(
      [40, undefined, undefined]
    );
    expect(accounts[1]).not.toHaveProperty("quota");

    await api.createCmftPool({ name: "Claude Max Pool", provider: "anthropic" }, cmd);
    await api.deleteCmftPool("pool_1", cmd);
    await api.createCmftAccount(
      "pool_1",
      {
        authKind: "oauth_token",
        credential: "oauth-secret",
        label: "team1@example.com",
        provider: "anthropic",
        sandboxId: "sbx_1",
      },
      cmd
    );
    await api.updateCmftAccount("acct_1", { enabled: false }, cmd);
    await api.assignCmftAccount("acct_1", null, cmd);
    expect(await api.refreshCmftAccount("acct_1", cmd)).toEqual({
      account_id: "acct_1",
      station_id: "st_1",
      requested: true,
    });
    await api.deleteCmftAccount("acct_1", cmd);

    expect(requests.map((r) => `${r.method} ${r.url}`)).toEqual([
      "GET https://salix.example/v1/comma/admin/cmft/projects?limit=100&offset=0&org_id=org_1",
      "GET https://salix.example/v1/comma/admin/cmft/projects/prj_1",
      "PUT https://salix.example/v1/comma/admin/cmft/projects/prj_1/mode",
      "POST https://salix.example/v1/comma/admin/cmft/projects/prj_1/sandboxes",
      "POST https://salix.example/v1/comma/admin/cmft/sandboxes/sbx_1/restart",
      "DELETE https://salix.example/v1/comma/admin/cmft/sandboxes/sbx_1",
      "GET https://salix.example/v1/comma/admin/cmft/pools?limit=100&offset=0",
      "POST https://salix.example/v1/comma/admin/cmft/pools",
      "DELETE https://salix.example/v1/comma/admin/cmft/pools/pool_1",
      "POST https://salix.example/v1/comma/admin/cmft/pools/pool_1/accounts",
      "PATCH https://salix.example/v1/comma/admin/cmft/accounts/acct_1",
      "PUT https://salix.example/v1/comma/admin/cmft/accounts/acct_1/assign",
      "POST https://salix.example/v1/comma/admin/cmft/accounts/acct_1/refresh",
      "DELETE https://salix.example/v1/comma/admin/cmft/accounts/acct_1",
    ]);
    // Each command names its exact target, the server's expected confirmation for the audited command.
    expect(requests.filter((r) => r.method !== "GET").map((r) => r.body)).toEqual([
      {
        confirmation: "cmft-set-project-mode:prj_1",
        execution_mode: "cmft",
        force: true,
        idempotency_key: "cmft:test:0001",
        reason: "Ops change",
      },
      expect.objectContaining({
        confirmation: "cmft-create-sandbox:prj_1",
        size: "large",
      }),
      expect.objectContaining({ confirmation: "cmft-restart-sandbox:sbx_1" }),
      expect.objectContaining({ confirmation: "cmft-delete-sandbox:sbx_1" }),
      expect.objectContaining({
        confirmation: "cmft-create-pool",
        name: "Claude Max Pool",
        provider: "anthropic",
      }),
      expect.objectContaining({ confirmation: "cmft-delete-pool:pool_1" }),
      expect.objectContaining({
        auth_kind: "oauth_token",
        confirmation: "cmft-add-account:pool_1",
        credential: "oauth-secret",
        sandbox_id: "sbx_1",
      }),
      expect.objectContaining({
        confirmation: "cmft-update-account:acct_1",
        enabled: false,
      }),
      expect.objectContaining({
        confirmation: "cmft-assign-account:acct_1",
        sandbox_id: null,
      }),
      expect.objectContaining({ confirmation: "cmft-refresh-account:acct_1" }),
      expect.objectContaining({ confirmation: "cmft-delete-account:acct_1" }),
    ]);
  });

  it("sends a monthly pool grant and its void as the business intent only", async () => {
    const requests: Array<{ body: Record<string, unknown>; path: string }> = [];
    const grantId = "7d3c2a91-4b8e-4f0a-9c1d-2e5f6a7b8c90";
    const fetchMock = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
      const url = new URL(String(input));
      requests.push({
        body: JSON.parse(String(init?.body)) as Record<string, unknown>,
        path: url.pathname,
      });
      return url.pathname.endsWith("/void")
        ? jsonResponse({
            command_id: "c0ffee00-0000-4000-8000-000000000000",
            grant_command_id: grantId,
            org_id: "org_acme",
            newly_voided: 2,
            voided: [],
            preserved_active: [],
          })
        : jsonResponse(
            {
              command_id: grantId,
              org_id: "org_acme",
              org_billing_account_id: "ba_acme",
              pool_billing_account_id: "ba_acme_pool",
              manual_ref_prefix: `comma_admin:${grantId}`,
              seats: 25,
              credits_per_month: 500_000_000,
              start_month: "2026-12",
              months: 3,
              idempotent: false,
              allocations: [],
            },
            201
          );
    });
    const api = createAdminApi({
      baseUrl: "https://admin.example.test",
      fetch: fetchMock,
      sessionTransport: sessionTransport(),
    });

    await api.grantOrganizationPool("org_acme", {
      confirmation: "grant-org-monthly-pool:acme-robotics:2026-12:3:25",
      idempotencyKey: "grant-org-monthly-pool:key-1",
      months: 3,
      reason: "Design partner renewal",
      seats: 25,
      startMonth: "2026-12",
    });
    await api.voidOrganizationPoolGrant("org_acme", grantId, {
      confirmation: `void-org-monthly-pool:acme-robotics:${grantId}`,
      idempotencyKey: "void-org-monthly-pool:key-2",
      reason: "Pilot ended",
    });

    expect(requests).toEqual([
      {
        path: "/v1/comma/admin/organizations/org_acme/pool-grants",
        body: {
          confirmation: "grant-org-monthly-pool:acme-robotics:2026-12:3:25",
          idempotency_key: "grant-org-monthly-pool:key-1",
          months: 3,
          reason: "Design partner renewal",
          seats: 25,
          start_month: "2026-12",
        },
      },
      {
        path: `/v1/comma/admin/organizations/org_acme/pool-grants/${grantId}/void`,
        body: {
          confirmation: `void-org-monthly-pool:acme-robotics:${grantId}`,
          idempotency_key: "void-org-monthly-pool:key-2",
          reason: "Pilot ended",
        },
      },
    ]);
  });
});

const sessionId = "11111111-1111-4111-8111-111111111111";

const refusal = (status: number, message: string, code: string) =>
  new AdminApiError({ code, message, status });

function makeLease(): SessionLease {
  return {
    closed: Deferred.makeUnsafe<void>(),
    email: "owner@example.com",
    sessionId,
    userId: "usr_admin",
  };
}

/** The real Admin API and fetch wrapper over `fetch`, for a signed-in lease. */
function adminApiHarness(options: {
  baseUrl: string;
  fetch: (input: string, init?: RequestInit) => Promise<Response>;
  lease?: SessionLease;
  refused?: (status: 401 | 409) => void;
}) {
  const lease = options.lease ?? makeLease();
  const session = AdminSession.of({
    lease: Effect.sync(() => (Deferred.isDoneUnsafe(lease.closed) ? undefined : lease)),
    refused: (_lease, status) => Effect.sync(() => options.refused?.(status)),
  });
  const layer = AdminApiLive.pipe(
    Layer.provide(
      Layer.merge(
        fakeFetchLayer(options.baseUrl, options.fetch),
        Layer.succeed(AdminSession, session)
      )
    )
  );
  const runtime = ManagedRuntime.make(layer);
  const api = runtime.runSync(AdminApi);
  const run = <A, E>(request: (api: AdminApiShape) => Effect.Effect<A, E>) =>
    runtime
      .runPromiseExit(request(api))
      .then((exit) =>
        Exit.isSuccess(exit)
          ? exit.value
          : Promise.reject(Exit.isFailure(exit) ? squash(exit) : undefined)
      );
  return {
    api,
    run,
    fork: <A, E>(request: (api: AdminApiShape) => Effect.Effect<A, E>) =>
      runtime.runFork(request(api)),
    interrupt: (fiber: Fiber.Fiber<unknown, unknown>) =>
      runtime.runPromise(Fiber.interrupt(fiber)),
    settle: flush,
  };
}

function squash(exit: Exit.Failure<unknown, unknown>) {
  return Cause.squash(exit.cause);
}

type PromiseApi = {
  [K in keyof AdminApiShape]: AdminApiShape[K] extends (
    ...args: infer P
  ) => Effect.Effect<infer A, unknown>
    ? (...args: P) => Promise<A>
    : () => Promise<Effect.Success<AdminApiShape[K]>>;
};

/** The Admin API with Promise results, as the old `createAdminApi` returned them. */
function createAdminApi(options: {
  baseUrl: string;
  fetch: (input: string, init?: RequestInit) => Promise<Response>;
  sessionTransport: { refused?: (status: 401 | 409) => void };
}) {
  const harness = adminApiHarness({
    baseUrl: options.baseUrl,
    fetch: options.fetch,
    ...(options.sessionTransport.refused
      ? { refused: options.sessionTransport.refused }
      : {}),
  });
  return new Proxy({} as PromiseApi, {
    get:
      (_target, name: keyof AdminApiShape) =>
      (...args: unknown[]) =>
        harness.run(() => {
          const member = harness.api[name] as
            | Effect.Effect<unknown, unknown>
            | ((...values: unknown[]) => Effect.Effect<unknown, unknown>);
          return Effect.isEffect(member) ? member : member(...args);
        }),
  });
}

/** A signed-in lease whose Session refusals go to `refused`. */
function sessionTransport(refused: (status: 401 | 409) => void = vi.fn()) {
  return { refused };
}

const cmftPageProject = (n: number) => ({
  project_id: `prj_${n}`,
  project_name: `Swarm ${n}`,
  org_id: "org_1",
  org_name: "Acme Corp",
  execution_mode: "cloud",
  eligible_station_ids: [],
  ready_for_cmft: false,
  sandboxes: [],
});
const cmftPagePool = (n: number) => ({
  id: `pool_${n}`,
  name: `Pool ${n}`,
  provider: "anthropic",
  accounts: [],
});
const cmftRange = (from: number, to: number) =>
  Array.from({ length: to - from + 1 }, (_, i) => from + i);
