import { act, cleanup, render, screen, waitFor, within } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { afterEach, describe, expect, it, vi } from "vitest";
import { createBftApi, settingsGeneralSchema, type BftOrgRole } from "../src/api";
import { messages } from "../src/messages";
import { ApiContext } from "../src/resource";
import { SettingsGeneralPage } from "../src/SettingsGeneralPage";
import { navigate } from "../src/router";
import { SwarmsPage } from "../src/SwarmsPage";

afterEach(cleanup);

const t = messages.swarms;
const g = messages.settings.general;

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { "content-type": "application/json" },
  });
const ok = (data: unknown, status = 200) => json(status, { ok: true, data });
const refused = (status: number, code: string, details: unknown = {}) =>
  json(status, { ok: false, error: { code, message: `server says ${code}`, details } });

type Route = (body: Record<string, unknown> | undefined, url: URL) => Response;

/** A dashboard API whose answers come from `routes`, keyed `METHOD /path`. */
function serve(routes: Record<string, Route>) {
  const calls: { key: string; body: Record<string, unknown> | undefined }[] = [];
  const fetch = vi.fn<typeof globalThis.fetch>(async (input, init) => {
    const url = new URL(String(input), "https://bft.example");
    const method = (init?.method ?? "GET").toUpperCase();
    const path = url.pathname.replace("/dashboard/api/v1/orgs/acme", "");
    const key = `${method} ${path}`;
    const body =
      typeof init?.body === "string"
        ? (JSON.parse(init.body) as Record<string, unknown>)
        : undefined;
    calls.push({ key, body });
    const route = routes[key];
    if (!route) throw new Error(`unexpected ${key}`);
    return route(body, url);
  });
  const api = createBftApi({ fetch, assignLocation: vi.fn(), csrfToken: () => "t" });
  return { api, calls, keys: () => calls.map((call) => call.key) };
}

const swarm = (id: string, name: string, kind = "standard") => ({
  id,
  name,
  slug: id,
  salix_group_id: `grp1_${id}`,
  status: "active",
  created_at: "2026-11-01T00:00:00Z",
  department_id: null,
  department_name: null,
  extra_targets: [],
  kind,
});

const page = (
  viewer: Record<string, unknown>,
  projects = [swarm("ops", "Ops desk")]
) => ({
  viewer: { can_create: false, can_manage_departments: false, ...viewer },
  departments: [],
  catalog_swarms: [],
  projects,
  next_cursor: null,
  department_counts: {},
  unassigned_count: projects.length,
});

const lin = { id: "usr_lin", name: "Lin Zhou", email: "lin@example.com" };
const ada = { id: "usr_ada", name: "Ada Park", email: "ada@example.com" };

const request = (fields: Record<string, unknown>) => ({
  id: "req_1",
  status: "pending",
  name: "Contracts review",
  reason: "Vendor contracts",
  requester: lin,
  lead: lin,
  decided_by: null,
  decided_at: null,
  decision_note: null,
  created_project_id: null,
  created_at: "2026-12-01T08:00:00Z",
  ...fields,
});

function renderSwarms(api: ReturnType<typeof serve>["api"], role: BftOrgRole) {
  return render(
    <ApiContext value={api}>
      <SwarmsPage org="acme" orgName="Acme Labs" role={role} />
    </ApiContext>
  );
}

describe("Agent Swarm creation with strict governance off", () => {
  it("keeps a member at the Swarm quota without any create or request entry", async () => {
    const server = serve({ "GET /projects": () => ok(page({ can_create: false })) });
    renderSwarms(server.api, "member");

    await screen.findByText("Ops desk");
    expect(screen.queryByRole("button", { name: t.create })).toBeNull();
    expect(screen.queryByRole("button", { name: t.request })).toBeNull();
    expect(screen.queryByText(t.myRequestsTitle)).toBeNull();
    expect(screen.queryByText(t.requestsTitle)).toBeNull();
    expect(server.keys()).toEqual(["GET /projects"]);
  });

  it("offers a member who may create only the department Swarm, without types", async () => {
    const user = userEvent.setup();
    const server = serve({ "GET /projects": () => ok(page({ can_create: true })) });
    renderSwarms(server.api, "member");

    await user.click(await screen.findByRole("button", { name: t.create }));
    const dialog = await screen.findByRole("dialog");
    expect(within(dialog).queryByRole("radiogroup")).toBeNull();
    expect(within(dialog).queryByText(t.kinds.cxo.label)).toBeNull();
  });
});

describe("Agent Swarm requests under strict governance", () => {
  it("lets a member request a Swarm, see it pending and cancel it", async () => {
    const user = userEvent.setup();
    const mine: ReturnType<typeof request>[] = [];
    const server = serve({
      "GET /projects": () =>
        ok(
          page({ can_create: false, can_request: true, strict_swarm_governance: true })
        ),
      "GET /project-creation-requests": () => ok({ requests: mine, next_cursor: null }),
      "POST /project-creation-requests": (body) => {
        const created = request({ name: body?.["name"], reason: body?.["reason"] });
        mine.unshift(created);
        return ok({ request: created }, 201);
      },
      "POST /project-creation-requests/req_1/cancel": () =>
        ok({ request: request({ status: "cancelled" }) }),
    });
    renderSwarms(server.api, "member");

    expect(await screen.findByText("Ops desk")).toBeInTheDocument();
    // Nothing asked yet: no list of requests.
    expect(screen.queryByText(t.myRequestsTitle)).toBeNull();
    expect(screen.queryByRole("button", { name: t.create })).toBeNull();

    await user.click(screen.getByRole("button", { name: t.request }));
    const dialog = await screen.findByRole("dialog");
    await user.type(
      within(dialog).getByRole("textbox", { name: t.nameLabel }),
      "Legal"
    );
    await user.type(
      within(dialog).getByRole("textbox", { name: /^Reason/ }),
      "Contracts"
    );
    await user.click(within(dialog).getByRole("button", { name: t.requestConfirm }));

    const panel = await screen.findByRole("region", { name: t.myRequestsTitle });
    expect(within(panel).getByText("Legal")).toBeInTheDocument();
    expect(within(panel).getByText(t.requestStatuses.pending)).toBeInTheDocument();
    expect(
      server.calls.find((call) => call.key === "POST /project-creation-requests")?.body
    ).toEqual({ name: "Legal", reason: "Contracts" });

    await user.click(
      within(panel).getByRole("button", { name: t.cancelRequestFor("Legal") })
    );
    const confirm = await screen.findByRole("dialog");
    await user.click(within(confirm).getByRole("button", { name: t.cancelRequest }));
    expect(
      await within(panel).findByText(t.requestStatuses.cancelled)
    ).toBeInTheDocument();
    expect(
      within(panel).queryByRole("button", { name: t.cancelRequestFor("Legal") })
    ).toBeNull();
  });

  it("says why a request was refused in its own words, never the code", async () => {
    const user = userEvent.setup();
    const server = serve({
      "GET /projects": () =>
        ok(
          page({ can_create: false, can_request: true, strict_swarm_governance: true })
        ),
      "GET /project-creation-requests": () => ok({ requests: [], next_cursor: null }),
      "POST /project-creation-requests": () =>
        refused(409, "too_many_pending_requests", { limit: 5 }),
    });
    renderSwarms(server.api, "admin");

    await user.click(await screen.findByRole("button", { name: t.request }));
    const dialog = await screen.findByRole("dialog");
    await user.type(
      within(dialog).getByRole("textbox", { name: t.nameLabel }),
      "Legal"
    );
    await user.click(within(dialog).getByRole("button", { name: t.requestConfirm }));

    expect(await within(dialog).findByRole("alert")).toHaveTextContent(
      t.requestErrors["too_many_pending_requests"] ?? ""
    );
    expect(dialog).not.toHaveTextContent("too_many_pending_requests");
    expect(dialog).not.toHaveTextContent("server says");
  });

  it("lets an owner approve a pending request and open the new Swarm", async () => {
    const user = userEvent.setup();
    let pending = [request({ lead: ada })];
    const server = serve({
      "GET /projects": () =>
        ok(
          page({
            can_create: true,
            strict_swarm_governance: true,
            existing_restricted_kinds: [],
          })
        ),
      "GET /project-creation-requests": (_body, url) => {
        expect(url.searchParams.get("status")).toBe("pending");
        return ok({ requests: pending, next_cursor: null });
      },
      "POST /project-creation-requests/req_1/approve": () => {
        pending = [];
        return ok({
          request: request({ status: "approved", created_project_id: "prj_new" }),
          project: {
            id: "prj_new",
            name: "Contracts review",
            slug: "contracts-review",
          },
        });
      },
    });
    renderSwarms(server.api, "owner");

    const queue = await screen.findByRole("region", { name: t.requestsTitle });
    const row = (await within(queue).findByText("Contracts review")).closest("tr");
    expect(row).not.toBeNull();
    expect(within(row as HTMLElement).getByText("lin@example.com")).toBeInTheDocument();
    expect(within(row as HTMLElement).getByText("Ada Park")).toBeInTheDocument();

    await user.click(
      within(queue).getByRole("button", { name: t.approveFor("Contracts review") })
    );
    const confirm = await screen.findByRole("dialog");
    expect(confirm).toHaveTextContent(t.approveBody("Contracts review", "Ada Park"));
    await user.click(within(confirm).getByRole("button", { name: t.approve }));

    expect(
      await within(queue).findByText(t.approved("Contracts review"))
    ).toBeInTheDocument();
    expect(within(queue).getByRole("link", { name: t.openSwarm })).toHaveAttribute(
      "href",
      expect.stringContaining("/projects/prj_new")
    );
    expect(await within(queue).findByText(t.requestsPendingEmpty)).toBeInTheDocument();
    // The list of Swarms reads again to show the new one.
    await waitFor(() =>
      expect(server.keys().filter((key) => key === "GET /projects")).toHaveLength(2)
    );
  });

  it("lets an owner reject with a note, and says when the lead has left", async () => {
    const user = userEvent.setup();
    const server = serve({
      "GET /projects": () =>
        ok(
          page({
            can_create: true,
            strict_swarm_governance: true,
            existing_restricted_kinds: [],
          })
        ),
      "GET /project-creation-requests": () =>
        ok({ requests: [request({})], next_cursor: null }),
      "POST /project-creation-requests/req_1/approve": () =>
        refused(409, "lead_not_member"),
      "POST /project-creation-requests/req_1/reject": () =>
        ok({ request: request({ status: "rejected", decision_note: "Covered" }) }),
    });
    renderSwarms(server.api, "owner");

    const queue = await screen.findByRole("region", { name: t.requestsTitle });
    await user.click(
      await within(queue).findByRole("button", {
        name: t.approveFor("Contracts review"),
      })
    );
    const approve = await screen.findByRole("dialog");
    await user.click(within(approve).getByRole("button", { name: t.approve }));
    expect(await within(approve).findByRole("alert")).toHaveTextContent(
      t.requestErrors["lead_not_member"] ?? ""
    );
    await user.click(
      within(approve).getByRole("button", { name: messages.common.cancel })
    );

    await user.click(
      within(queue).getByRole("button", { name: t.rejectFor("Contracts review") })
    );
    const reject = await screen.findByRole("dialog");
    await user.type(within(reject).getByRole("textbox", { name: /^Note/ }), "Covered");
    await user.click(within(reject).getByRole("button", { name: t.reject }));
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(
      server.calls.find(
        (call) => call.key === "POST /project-creation-requests/req_1/reject"
      )?.body
    ).toEqual({ note: "Covered" });
  });

  it("shows no queue to an owner while governance is off", async () => {
    const server = serve({
      "GET /projects": () =>
        ok(page({ can_create: true, existing_restricted_kinds: [] })),
    });
    renderSwarms(server.api, "owner");

    await screen.findByText("Ops desk");
    expect(screen.queryByText(t.requestsTitle)).toBeNull();
    expect(server.keys()).toEqual(["GET /projects"]);
  });
});

describe("restricted Agent Swarm types", () => {
  it("lets an owner pick the privacy bot and greys out a CXO Swarm that exists", async () => {
    const user = userEvent.setup();
    const server = serve({
      "GET /projects": () =>
        ok({
          ...page(
            {
              can_create: true,
              can_manage_departments: true,
              existing_restricted_kinds: ["cxo"],
            },
            [swarm("ops", "Ops desk"), swarm("board", "Leadership desk", "cxo")]
          ),
          departments: [{ id: "dept_ops", name: "Operations", targets: [] }],
        }),
      "POST /projects": (body) =>
        ok(swarm("quiet", String(body?.["name"]), "privacy"), 201),
    });
    renderSwarms(server.api, "owner");

    const cxoRow = (await screen.findByText("Leadership desk")).closest("tr");
    expect(within(cxoRow as HTMLElement).getByText(t.kindTags.cxo)).toBeInTheDocument();

    await user.click(screen.getByRole("button", { name: t.create }));
    const dialog = await screen.findByRole("dialog");
    const types = within(dialog).getByRole("radiogroup", { name: t.kindLabel });
    expect(
      within(types).getByRole("radio", { name: /Department Agent Swarm/ })
    ).toBeChecked();
    const cxo = within(types).getByRole("radio", {
      name: new RegExp(t.kinds.cxo.label),
    });
    expect(cxo).toBeDisabled();
    expect(cxo.closest("label")).toHaveTextContent(t.kindTaken);
    expect(within(dialog).getByText(t.departmentLabel)).toBeInTheDocument();

    await user.click(
      within(types).getByRole("radio", { name: new RegExp(t.kinds.privacy.label) })
    );
    // A restricted Swarm belongs to no department.
    expect(within(dialog).queryByText(t.departmentLabel)).toBeNull();
    await user.type(
      within(dialog).getByRole("textbox", { name: t.nameLabel }),
      "Quiet"
    );
    await user.click(within(dialog).getByRole("button", { name: t.createConfirm }));

    await waitFor(() =>
      expect(server.calls.find((call) => call.key === "POST /projects")?.body).toEqual({
        name: "Quiet",
        slug: "quiet",
        kind: "privacy",
      })
    );
  });

  it("keeps the server's words for a refusal that is not about governance", async () => {
    const user = userEvent.setup();
    const server = serve({
      "GET /projects": () =>
        ok(page({ can_create: true, existing_restricted_kinds: [] })),
      "POST /projects": () => refused(403, "forbidden"),
    });
    renderSwarms(server.api, "owner");

    await user.click(await screen.findByRole("button", { name: t.create }));
    const dialog = await screen.findByRole("dialog");
    await user.type(
      within(dialog).getByRole("textbox", { name: t.nameLabel }),
      "Board"
    );
    await user.click(within(dialog).getByRole("button", { name: t.createConfirm }));
    const alert = await within(dialog).findByRole("alert");
    expect(alert).toHaveTextContent("server says forbidden");
    expect(alert).not.toHaveTextContent(t.requestErrors["forbidden"] ?? "");
  });

  it("says a type is already taken in its own words", async () => {
    const user = userEvent.setup();
    const server = serve({
      "GET /projects": () =>
        ok(page({ can_create: true, existing_restricted_kinds: [] })),
      "POST /projects": () => refused(409, "swarm_kind_taken"),
    });
    renderSwarms(server.api, "owner");

    await user.click(await screen.findByRole("button", { name: t.create }));
    const dialog = await screen.findByRole("dialog");
    await user.click(
      within(dialog).getByRole("radio", { name: new RegExp(t.kinds.cxo.label) })
    );
    await user.type(
      within(dialog).getByRole("textbox", { name: t.nameLabel }),
      "Board"
    );
    await user.click(within(dialog).getByRole("button", { name: t.createConfirm }));
    expect(await within(dialog).findByRole("alert")).toHaveTextContent(
      t.requestErrors["swarm_kind_taken"] ?? ""
    );
  });
});

const general = settingsGeneralSchema.parse({
  organization: { name: "Acme Labs", slug: "acme", icon: null, default_locale: null },
  locale_options: [{ label: "English", value: "en" }],
  cli: {
    api_base_url: "https://bft.example",
    install_command: "install bft",
    login_command: "bft auth login",
    sessions: [],
    sessions_truncated: false,
  },
});

function renderGeneral(api: ReturnType<typeof serve>["api"], role: BftOrgRole) {
  return render(
    <ApiContext value={api}>
      <SettingsGeneralPage
        data={general}
        onSaved={() => undefined}
        org="acme"
        role={role}
      />
    </ApiContext>
  );
}

describe("the strict governance switch", () => {
  it("lets an owner turn it on after confirming what it changes", async () => {
    const user = userEvent.setup();
    const server = serve({
      "GET /settings/swarm-governance": () => ok({ strict_swarm_governance: false }),
      "PUT /settings/swarm-governance": (body) =>
        ok({ strict_swarm_governance: body?.["strict_swarm_governance"] }),
    });
    renderGeneral(server.api, "owner");

    const toggle = await screen.findByRole("switch", {
      name: new RegExp(g.governanceToggle),
    });
    expect(toggle).not.toBeChecked();
    for (const effect of g.governanceEffects) {
      expect(screen.getByText(effect)).toBeInTheDocument();
    }

    await user.click(toggle);
    const confirm = await screen.findByRole("dialog");
    expect(confirm).toHaveTextContent(g.governanceOnBody);
    expect(toggle).not.toBeChecked();
    await user.click(
      within(confirm).getByRole("button", { name: g.governanceOnConfirm })
    );

    await waitFor(() => expect(toggle).toBeChecked());
    expect(
      server.calls.find((call) => call.key === "PUT /settings/swarm-governance")?.body
    ).toEqual({ strict_swarm_governance: true });
  });

  it("names the Swarms with several leads when turning it on is refused", async () => {
    const user = userEvent.setup();
    const server = serve({
      "GET /settings/swarm-governance": () => ok({ strict_swarm_governance: false }),
      "PUT /settings/swarm-governance": () =>
        refused(409, "multiple_swarm_leads", {
          swarms: [
            { id: "p1", name: "Ops desk" },
            { id: "p2", name: "Sales desk" },
          ],
        }),
    });
    renderGeneral(server.api, "owner");

    await user.click(
      await screen.findByRole("switch", { name: new RegExp(g.governanceToggle) })
    );
    const confirm = await screen.findByRole("dialog");
    await user.click(
      within(confirm).getByRole("button", { name: g.governanceOnConfirm })
    );
    expect(await within(confirm).findByRole("alert")).toHaveTextContent(
      g.governanceMultipleLeads("Ops desk, Sales desk")
    );
  });

  it("shows an admin the switch read-only", async () => {
    const server = serve({
      "GET /settings/swarm-governance": () => ok({ strict_swarm_governance: true }),
    });
    renderGeneral(server.api, "admin");

    const toggle = await screen.findByRole("switch", {
      name: new RegExp(g.governanceToggle),
    });
    expect(toggle).toBeChecked();
    expect(toggle).toBeDisabled();
    expect(screen.getByText(g.governanceOwnerOnly)).toBeInTheDocument();
  });
});

const hireLink = (value: unknown) =>
  `/orgs/acme/projects#hire=${Buffer.from(JSON.stringify(value)).toString("base64url")}`;

// A link to the same page changes only the fragment.
const follow = (href: string) =>
  act(() => {
    window.history.pushState(null, "", href);
    window.dispatchEvent(new HashChangeEvent("hashchange"));
  });

describe("an agent's drafted hire (#hire= link)", () => {
  const o = messages.operators;
  const hireOptions = {
    can_create: true,
    can_assign_department: false,
    members: [lin, ada],
    members_complete: true,
    departments: [],
    plugins: [{ plugin_id: "plg1_1", name: "Linear", description: null }],
    plugins_status: "ok",
    recommended_plugins: {},
    handover_sources: [],
    defaults: { timezone: "UTC", work_beat_cron: "0 9 * * 1-5" },
  };
  const drafted = {
    v: 1,
    role_template: "customer_support",
    name: "售后客服同事",
    charter: "在售后群答疑。\n红线：不承诺退款。",
  };

  afterEach(() => window.history.replaceState(null, "", "/"));

  const owner: BftOrgRole = "owner";

  function renderLinked(href: string) {
    window.history.replaceState(null, "", href);
    const server = serve({
      "GET /projects": () => ok(page({ can_create: true })),
      "GET /operators/hire-options": () => ok(hireOptions),
    });
    render(
      <ApiContext value={server.api}>
        <SwarmsPage org="acme" orgName="Acme Labs" role={owner} viewerId={ada.id} />
      </ApiContext>
    );
    return server;
  }

  it("opens the hire with the draft once, leads it by the viewer and sends nothing on cancel", async () => {
    const user = userEvent.setup();
    const server = renderLinked(hireLink(drafted));

    // The dialog shows the form once the hire options are read.
    expect(await screen.findByDisplayValue(drafted.name)).toBeInTheDocument();
    const dialog = screen.getByRole("dialog");
    expect(within(dialog).getByText(o.draftNotice)).toBeInTheDocument();
    expect(within(dialog).getByText("Ada Park · ada@example.com")).toBeInTheDocument();
    expect(window.location.hash).toBe("");
    expect(window.location.pathname).toBe("/orgs/acme/projects");

    await user.click(
      within(dialog).getByRole("button", { name: messages.common.cancel })
    );
    await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    expect(server.keys().filter((key) => !key.startsWith("GET "))).toEqual([]);

    // The usual hire is not an agent's draft.
    await user.click(screen.getByRole("button", { name: o.hire }));
    expect(
      await screen.findByDisplayValue(o.templates.customer_support.name)
    ).toBeInTheDocument();
    expect(screen.queryByText(o.draftNotice)).toBeNull();
  });

  it("opens each new link while the page is open, never over a hire being edited", async () => {
    const user = userEvent.setup();
    renderLinked(hireLink(drafted));
    const other = { ...drafted, name: "夜班客服同事" };
    const cancel = async () => {
      await user.click(screen.getByRole("button", { name: messages.common.cancel }));
      await waitFor(() => expect(screen.queryByRole("dialog")).toBeNull());
    };
    expect(await screen.findByDisplayValue(drafted.name)).toBeInTheDocument();
    // A new link while this hire is open: its form stays as it is.
    await user.type(screen.getByDisplayValue(drafted.name), "二号");
    follow(hireLink(other));
    expect(window.location.hash).toBe("");
    expect(screen.getByDisplayValue(`${drafted.name}二号`)).toBeInTheDocument();
    expect(screen.queryByDisplayValue(other.name)).toBeNull();
    await cancel();

    follow(hireLink(other));
    expect(await screen.findByDisplayValue(other.name)).toBeInTheDocument();
    expect(window.location.hash).toBe("");
    await cancel();

    // The same link again, then one followed inside the dashboard.
    follow(hireLink(other));
    expect(await screen.findByDisplayValue(other.name)).toBeInTheDocument();
    await cancel();
    act(() => navigate(hireLink(drafted)));
    expect(await screen.findByDisplayValue(drafted.name)).toBeInTheDocument();
    expect(window.location.hash).toBe("");
    await cancel();

    // A link that is not usable leaves the address and opens nothing.
    follow(hireLink({ ...drafted, plugin_ids: ["plg1_1"] }));
    expect(window.location.hash).toBe("");
    expect(screen.queryByRole("dialog")).toBeNull();
  });

  it("opens nothing for a draft that sets anything else, and still clears the address", async () => {
    renderLinked(hireLink({ ...drafted, lead_user_id: lin.id }));

    await screen.findByText("Ops desk");
    expect(screen.queryByRole("dialog")).toBeNull();
    expect(window.location.hash).toBe("");
  });
});
