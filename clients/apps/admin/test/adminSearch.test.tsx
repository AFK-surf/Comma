import { screen } from "@comma/test-utils/render";
import userEvent from "@testing-library/user-event";
import { SubscriptionRef } from "effect";
import { expect, it, vi } from "vitest";
import type { AdminLookup, AdminUser } from "../src/adminApi";
import { makeSearchModel } from "../src/adminSearch";
import { AdminSearchPalette } from "../src/AdminSearchPalette";
import { mountModel, ok, settle, onTestClock } from "./support";

const ada: AdminUser = { id: "usr_ada", email: "ada@example.com", name: "Ada" };

it("waits for typing to pause, searches once, and opens the chosen account", async () => {
  const lookup = vi.fn(
    (): ReturnType<typeof ok<AdminLookup>> =>
      ok({ data: [{ match: "email", user: ada, workspace: null }] })
  );
  const view = mountModel(makeSearchModel, { api: { lookup } });
  const onOpenUser = vi.fn();
  view.render(
    <AdminSearchPalette
      model={view.model}
      onOpenOrganization={vi.fn()}
      onOpenSection={vi.fn()}
      onOpenUser={onOpenUser}
      sections={[{ label: "Users", section: "users" }]}
    />
  );
  await onTestClock(view.runtime.runPromise(view.model.setOpen(true)));
  await settle();
  const user = userEvent.setup({ delay: null });

  const input = screen.getByRole("combobox", {
    name: "Search accounts and Organizations",
  });
  await user.click(input);
  await user.paste("a");
  await settle();
  expect(screen.getAllByText(/Type an email, slug or name/).length).toBeGreaterThan(0);

  await user.paste("da@");
  await settle();
  expect(lookup).not.toHaveBeenCalled();
  await view.advance("250 millis");
  expect(lookup).toHaveBeenCalledTimes(1);
  expect(lookup).toHaveBeenCalledWith("ada@");

  await user.click(screen.getByRole("option", { name: /ada@example\.com/ }));
  await settle();
  expect(onOpenUser).toHaveBeenCalledWith("usr_ada");
  const state = await onTestClock(
    view.runtime.runPromise(SubscriptionRef.get(view.model.state))
  );
  expect(state).toEqual({ open: false, query: "", results: { status: "idle" } });
});

it("opens a found Organization, and says so when Organizations can't be searched", async () => {
  const lookup = vi
    .fn()
    .mockReturnValueOnce(
      ok<AdminLookup>({
        data: [{ match: "email", user: ada, workspace: null }],
        organizations: [
          {
            id: "org_acme",
            slug: "acme-robotics",
            name: "Acme Robotics",
            status: "active",
          },
        ],
        organizations_unavailable: false,
      })
    )
    .mockReturnValueOnce(
      ok<AdminLookup>({
        data: [{ match: "email", user: ada, workspace: null }],
        organizations: [],
        organizations_unavailable: true,
      })
    );
  const view = mountModel(makeSearchModel, { api: { lookup } });
  const onOpenOrganization = vi.fn();
  view.render(
    <AdminSearchPalette
      model={view.model}
      onOpenOrganization={onOpenOrganization}
      onOpenSection={vi.fn()}
      onOpenUser={vi.fn()}
      sections={[{ label: "Users", section: "users" }]}
    />
  );
  await onTestClock(view.runtime.runPromise(view.model.setOpen(true)));
  await settle();
  const user = userEvent.setup({ delay: null });
  const input = screen.getByRole("combobox", {
    name: "Search accounts and Organizations",
  });
  await user.click(input);
  await user.paste("acme");
  await view.advance("250 millis");
  await user.click(screen.getByRole("option", { name: /Acme Robotics/ }));
  await settle();
  expect(onOpenOrganization).toHaveBeenCalledWith("org_acme");

  await onTestClock(view.runtime.runPromise(view.model.setOpen(true)));
  await settle();
  await user.click(
    screen.getByRole("combobox", { name: "Search accounts and Organizations" })
  );
  await user.paste("ada");
  await view.advance("250 millis");
  // The accounts still show; the Organizations notice is not something to open.
  expect(screen.getByRole("option", { name: /ada@example\.com/ })).toBeTruthy();
  const notice = screen.getByRole("option", {
    name: /Organizations can’t be searched/,
  });
  expect(notice.getAttribute("aria-disabled")).toBe("true");
});

it("says Organizations can't be searched when CFT doesn't answer and nothing else is found", async () => {
  const lookup = vi.fn(() =>
    ok<AdminLookup>({ data: [], organizations: [], organizations_unavailable: true })
  );
  const view = mountModel(makeSearchModel, { api: { lookup } });
  view.render(
    <AdminSearchPalette
      model={view.model}
      onOpenOrganization={vi.fn()}
      onOpenSection={vi.fn()}
      onOpenUser={vi.fn()}
      sections={[{ label: "Users", section: "users" }]}
    />
  );
  await onTestClock(view.runtime.runPromise(view.model.setOpen(true)));
  await settle();
  const user = userEvent.setup({ delay: null });
  await user.click(
    screen.getByRole("combobox", { name: "Search accounts and Organizations" })
  );
  await user.paste("acme");
  await view.advance("250 millis");
  expect(lookup).toHaveBeenCalledWith("acme");
  // What a sighted operator sees: the empty state's visible text, not its screen-reader description.
  const empty = document.querySelector('[data-slot="command-palette-empty"]')!;
  const visible = [...empty.children]
    .filter((child) => !child.classList.contains("sr-only"))
    .map((child) => child.textContent)
    .join(" ");
  expect(visible).toContain("Organizations can’t be searched right now");
  expect(visible).not.toContain("Nothing found");
  expect(
    screen.queryByRole("option", { name: /Organizations can’t be searched/ })
  ).toBeNull();
});
