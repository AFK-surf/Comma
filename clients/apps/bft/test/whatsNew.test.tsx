import { cleanup, render, screen } from "@testing-library/react";
import userEvent from "@testing-library/user-event";
import { useState } from "react";
import { afterEach, describe, expect, it } from "vitest";
import type { ChangelogEntry } from "../src/changelog";
import { messages } from "../src/messages";
import { WhatsNew } from "../src/WhatsNew";

const t = messages.whatsNew;

class MemoryStorage implements Storage {
  private readonly items = new Map<string, string>();
  get length() {
    return this.items.size;
  }
  clear() {
    this.items.clear();
  }
  getItem(key: string) {
    return this.items.get(key) ?? null;
  }
  key(index: number) {
    return [...this.items.keys()][index] ?? null;
  }
  removeItem(key: string) {
    this.items.delete(key);
  }
  setItem(key: string, value: string) {
    this.items.set(key, value);
  }
}

const entries: ChangelogEntry[] = [
  {
    id: "2026-12-10",
    title: "Newest update",
    items: ["You can now do the new thing."],
  },
  { id: "2026-12-03", title: "Older update", items: ["You could do the old thing."] },
];

function Harness({
  entries: list = entries,
  storage,
  userId = "user-1",
}: {
  entries?: ChangelogEntry[];
  storage: Storage | undefined;
  userId?: string;
}) {
  const [open, setOpen] = useState(false);
  return (
    <>
      <button onClick={() => setOpen(true)} type="button">
        menu
      </button>
      <WhatsNew
        entries={list}
        key={userId}
        listOpen={open}
        onListOpenChange={setOpen}
        storage={storage}
        userId={userId}
      />
    </>
  );
}

const toast = () => screen.queryByTestId("whats-new-toast");

afterEach(cleanup);

describe("WhatsNew", () => {
  it("tells a user about the newest update once, until they close it", async () => {
    const storage = new MemoryStorage();
    const first = render(<Harness storage={storage} />);
    expect(toast()).toHaveTextContent(t.toastTitle);
    expect(toast()).toHaveTextContent("Newest update");

    await userEvent.click(screen.getByRole("button", { name: "Dismiss notification" }));
    expect(toast()).toBeNull();
    first.unmount();

    // The next visit in this browser shows nothing.
    render(<Harness storage={storage} />);
    expect(toast()).toBeNull();
  });

  it("opens the full list from the toast and counts that as seen", async () => {
    const storage = new MemoryStorage();
    const first = render(<Harness storage={storage} />);
    await userEvent.click(screen.getByRole("button", { name: t.seeAll }));

    const dialog = screen.getByRole("dialog");
    expect(dialog).toHaveTextContent("Newest update");
    expect(dialog).toHaveTextContent("You could do the old thing.");
    expect(toast()).toBeNull();
    first.unmount();

    render(<Harness storage={storage} />);
    expect(toast()).toBeNull();
  });

  it("shows again when a newer update ships, and to each user of the browser", () => {
    const storage = new MemoryStorage();
    storage.setItem("bft.changelog.seen:user-1", "2026-12-03");
    const first = render(<Harness storage={storage} />);
    expect(toast()).toHaveTextContent("Newest update");
    first.unmount();

    storage.setItem("bft.changelog.seen:user-1", "2026-12-10");
    const second = render(<Harness storage={storage} />);
    expect(toast()).toBeNull();
    second.unmount();

    render(<Harness storage={storage} userId="user-2" />);
    expect(toast()).toHaveTextContent("Newest update");
  });

  it("does not show the toast again after the list was read from the menu", async () => {
    render(<Harness storage={new MemoryStorage()} />);
    expect(toast()).not.toBeNull();

    await userEvent.click(screen.getByRole("button", { name: "menu" }));
    await userEvent.keyboard("{Escape}");
    expect(screen.queryByRole("dialog")).toBeNull();
    expect(toast()).toBeNull();
  });

  it("keeps the list reachable from the menu after the toast is gone", async () => {
    const storage = new MemoryStorage();
    storage.setItem("bft.changelog.seen:user-1", "2026-12-10");
    render(<Harness storage={storage} />);
    expect(toast()).toBeNull();

    await userEvent.click(screen.getByRole("button", { name: "menu" }));
    expect(screen.getByRole("dialog")).toHaveTextContent("Older update");
  });

  it("still works when the browser blocks storage", async () => {
    const blocked = new MemoryStorage();
    blocked.getItem = () => {
      throw new Error("SecurityError");
    };
    blocked.setItem = () => {
      throw new Error("QuotaExceededError");
    };
    render(<Harness storage={blocked} />);
    await userEvent.click(screen.getByRole("button", { name: "Dismiss notification" }));
    expect(toast()).toBeNull();
  });

  it("shows nothing when there is no entry", () => {
    render(<Harness entries={[]} storage={new MemoryStorage()} />);
    expect(toast()).toBeNull();
  });
});
