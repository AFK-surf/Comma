import "@comma/ui/styles.css";
import "@comma/app/styles.css";
import { act, cleanup, render, screen } from "@comma/test-utils/render";
import { createScriptedCore } from "@comma/test-utils/scripted-core";
import {
  createMemoryHistory,
  createRootRoute,
  createRouter,
  RouterProvider,
} from "@tanstack/react-router";
import { shellLayout } from "@comma/ui/tokens";
import { afterEach, expect, it } from "vitest";
import { defaultCommaClientSettings } from "@comma/native-bridge";
import { CommaAuthContext, type CommaAuthContextValue } from "../../auth-context";
import { CommaWebClientSettingsProvider } from "../../commaClientSettings";
import { HomeSpacesScope } from "../../homeSpacesFlag";
import { PeopleRoute } from "../PeopleRoute";

afterEach(cleanup);

const me = {
  apiBaseUrl: "https://comma.test",
  authenticated: true,
  userId: "u_me",
  userEmail: "lin@example.com",
  userDisplayName: "Lin",
  signOut: () => undefined,
} as unknown as CommaAuthContextValue;

const person = (id: string, name: string) => ({
  id,
  name,
  email: `${id}@example.com`,
  avatar: null,
  sends: null,
  receives: [],
  waiting: null,
  lastAt: null,
  lastTitle: null,
});

const requests = {
  workspace: "ws_1",
  people: [person("ines", "Ines Costa"), person("maya", "Maya Chen")],
  grants: [],
  targets: [],
  incoming: [],
  received: [],
  sent: [],
  links: [],
  own: "review",
  error: false,
};

const box = (element: Element) => element.getBoundingClientRect();

it("leaves air round each face, and lines the header up with the rows' content", async () => {
  const workspace = { id: "ws_1", groupId: "grp_1", kind: "personal", name: "Lin" };
  const core = createScriptedCore({
    values: ({ topic }) =>
      topic === "workspace"
        ? { status: "ready", selected: true, workspace }
        : topic === "taskRequests"
          ? requests
          : undefined,
  });
  const router = createRouter({
    history: createMemoryHistory({ initialEntries: ["/"] }),
    routeTree: createRootRoute({ component: PeopleRoute }),
  });
  render(
    <CommaAuthContext.Provider value={me}>
      <CommaWebClientSettingsProvider
        initialSettings={{ ...defaultCommaClientSettings, peopleEnabled: true }}
      >
        <div style={{ display: "flex", height: 600, width: 1100 }}>
          {core.wrap(
            <HomeSpacesScope enabled>
              <RouterProvider router={router} />
            </HomeSpacesScope>
          )}
        </div>
      </CommaWebClientSettingsProvider>
    </CommaAuthContext.Provider>
  );
  await act(() => router.load());
  const rows = screen.getAllByRole("option");
  expect(rows).toHaveLength(2);
  const [first, second] = rows.map(box);
  const face = box(screen.getAllByRole("option")[0]!.firstElementChild!);
  expect(face.top - first!.top).toBeGreaterThanOrEqual(6);
  expect(first!.bottom - face.bottom).toBeGreaterThanOrEqual(6);
  expect(second!.top - first!.bottom).toBe(2);

  const title = box(screen.getByRole("heading", { name: "People" }));
  const add = box(screen.getByRole("button", { name: "Add" }).querySelector("svg")!);
  expect(title.left).toBe(face.left);
  expect(first!.right - add.right).toBe(face.left - first!.left);
  // The rows stand as far from the canvas as the sidebar's inset says.
  expect(box(screen.getByTestId("people-canvas")).left - first!.right).toBe(
    shellLayout.sidebarInsetEnd
  );
});
