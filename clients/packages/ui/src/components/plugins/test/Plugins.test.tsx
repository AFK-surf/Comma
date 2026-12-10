import userEvent from "@testing-library/user-event";
import { render, screen, within } from "@comma/test-utils/render";
import { describe, expect, it, vi } from "vitest";
import {
  PluginCatalog,
  PluginDetail,
  PluginInstalledList,
  PluginListItem,
  type PluginCategory,
  type PluginDefinition,
} from "../Plugins";
import { SkillFileSource } from "../SkillFileBrowser";

const highlightInWorker = vi.hoisted(() =>
  vi.fn<(text: string, language: string, theme: string) => Promise<never>>(
    () => new Promise(() => {})
  )
);
vi.mock("../../markdown-stream/shikiHighlightWorkerClient", () => ({
  renderCodeHighlightInWorker: highlightInWorker,
}));

const notionPlugin: PluginDefinition = {
  id: "notion",
  name: "Notion",
  summary: "Search and update your workspace",
};

const linearPlugin: PluginDefinition = {
  id: "linear",
  name: "Linear",
  summary: "Plan and track product work",
};

describe("Plugins", () => {
  it("renders installed plugins as openable cards and reports pointer opens", async () => {
    const user = userEvent.setup();
    const onPluginOpen = vi.fn();

    render(
      <PluginCatalog
        categories={[]}
        installedPlugins={[notionPlugin]}
        onPluginOpen={onPluginOpen}
      />
    );

    const openButton = screen.getByRole("button", {
      name: "View Notion plugin details",
    });

    expect(openButton).toHaveAttribute("data-slot", "plugin-installed-card");
    expect(openButton).toHaveClass("comma-plugin-card");
    expect(within(openButton).getByText("Installed")).toBeInTheDocument();

    await user.click(openButton);

    expect(onPluginOpen).toHaveBeenCalledOnce();
    expect(onPluginOpen).toHaveBeenCalledWith(notionPlugin, "pointer");
  });

  it("keeps the details and Add buttons as siblings and does not open from Add", async () => {
    const user = userEvent.setup();
    const onAction = vi.fn();
    const onOpen = vi.fn();

    render(
      <PluginListItem
        actionLabel="Add"
        onAction={onAction}
        onOpen={onOpen}
        plugin={linearPlugin}
      />
    );

    const openButton = screen.getByRole("button", {
      name: "View Linear plugin details",
    });
    const addButton = screen.getByRole("button", { name: "Add Linear" });

    expect(openButton.parentElement).toBe(addButton.parentElement);
    expect(openButton).not.toContainElement(addButton);
    expect(addButton).not.toContainElement(openButton);

    await user.click(addButton);

    expect(onAction).toHaveBeenCalledOnce();
    expect(onAction).toHaveBeenCalledWith(linearPlugin);
    expect(onOpen).not.toHaveBeenCalled();
  });

  it("opens the shared Collapse and removes Show all after expansion", async () => {
    const user = userEvent.setup();
    const onPluginInstall = vi.fn();
    const onPluginOpen = vi.fn();
    const plugins = [
      notionPlugin,
      linearPlugin,
      {
        id: "github",
        icon: <svg data-testid="github-show-all-icon" />,
        name: "GitHub",
        summary: "Work with repositories",
      },
      {
        id: "slack",
        icon: <svg data-testid="slack-show-all-icon" />,
        name: "Slack",
        summary: "Collaborate with your team",
      },
    ] satisfies readonly PluginDefinition[];
    const { container } = render(
      <PluginCatalog
        categories={[
          {
            id: "productivity",
            name: "Productivity",
            plugins,
          },
        ]}
        categoryPreviewCount={2}
        onPluginInstall={onPluginInstall}
        onPluginOpen={onPluginOpen}
      />
    );

    expect(screen.getByText("Notion")).toBeInTheDocument();
    expect(screen.getByText("Linear")).toBeInTheDocument();
    expect(screen.queryByText("GitHub")).not.toBeInTheDocument();
    expect(container.querySelector(".collapse-container")).toHaveAttribute(
      "data-state",
      "closed"
    );

    const showAllButton = screen.getByRole("button", {
      name: "Show all Productivity plugins",
    });
    expect(showAllButton).toHaveAttribute("aria-expanded", "false");
    expect(within(showAllButton).getByTestId("github-show-all-icon")).toBeVisible();
    expect(within(showAllButton).getByTestId("slack-show-all-icon")).toBeVisible();
    expect(showAllButton.querySelectorAll("[data-plugin-id]")).toHaveLength(2);

    await user.click(showAllButton);

    expect(screen.getByText("GitHub")).toBeInTheDocument();
    expect(screen.getByText("Slack")).toBeInTheDocument();
    expect(
      screen.queryByRole("button", { name: "Show all Productivity plugins" })
    ).toBeNull();
    expect(
      screen.getByRole("button", { name: "View GitHub plugin details" })
    ).toHaveFocus();

    await user.tab();
    expect(screen.getByRole("button", { name: "Add GitHub" })).toHaveFocus();
    expect(container.querySelector(".collapse-container")).toHaveAttribute(
      "data-state",
      "open"
    );
  });

  it("shows a single overflow plugin directly without Show all", () => {
    render(
      <PluginCatalog
        categories={[
          {
            id: "productivity",
            name: "Productivity",
            plugins: [
              notionPlugin,
              linearPlugin,
              {
                id: "github",
                name: "GitHub",
                summary: "Work with repositories",
              },
            ],
          },
        ]}
        categoryPreviewCount={2}
      />
    );

    expect(screen.getByText("GitHub")).toBeVisible();
    expect(
      screen.queryByRole("button", { name: "Show all Productivity plugins" })
    ).toBeNull();
  });

  it("gives focus only to the latest controlled expansion request", async () => {
    const user = userEvent.setup();
    const categories = [
      {
        id: "productivity",
        name: "Productivity",
        plugins: [
          notionPlugin,
          linearPlugin,
          {
            id: "github",
            name: "GitHub",
            summary: "Work with repositories",
          },
          {
            id: "jira",
            name: "Jira",
            summary: "Track issues",
          },
        ],
      },
      {
        id: "collaboration",
        name: "Collaboration",
        plugins: [
          {
            id: "docs",
            name: "Docs",
            summary: "Write together",
          },
          {
            id: "chat",
            name: "Chat",
            summary: "Talk together",
          },
          {
            id: "huddles",
            name: "Huddles",
            summary: "Meet together",
          },
          {
            id: "calls",
            name: "Calls",
            summary: "Call together",
          },
        ],
      },
    ] satisfies readonly PluginCategory[];
    const props = {
      categories,
      categoryPreviewCount: 2,
      onExpandedCategoryIdsChange: vi.fn(),
      onPluginOpen: vi.fn(),
    };
    const { rerender } = render(<PluginCatalog {...props} expandedCategoryIds={[]} />);

    await user.click(
      screen.getByRole("button", {
        name: "Show all Productivity plugins",
      })
    );
    await user.click(
      screen.getByRole("button", {
        name: "Show all Collaboration plugins",
      })
    );

    rerender(
      <PluginCatalog
        {...props}
        expandedCategoryIds={["productivity", "collaboration"]}
      />
    );

    expect(
      screen.getByRole("button", { name: "View Huddles plugin details" })
    ).toHaveFocus();
    expect(
      screen.getByRole("button", { name: "View GitHub plugin details" })
    ).not.toHaveFocus();
  });

  it("restores focus to Show all after a controlled collapse", () => {
    const category = {
      id: "productivity",
      name: "Productivity",
      plugins: [
        notionPlugin,
        linearPlugin,
        {
          id: "github",
          name: "GitHub",
          summary: "Work with repositories",
        },
        {
          id: "jira",
          name: "Jira",
          summary: "Track issues",
        },
      ],
    } satisfies PluginCategory;
    const props = {
      categories: [category],
      categoryPreviewCount: 2,
      onExpandedCategoryIdsChange: vi.fn(),
      onPluginOpen: vi.fn(),
    };
    const { rerender } = render(
      <PluginCatalog {...props} expandedCategoryIds={["productivity"]} />
    );

    screen.getByRole("button", { name: "View GitHub plugin details" }).focus();
    rerender(<PluginCatalog {...props} expandedCategoryIds={[]} />);

    expect(
      screen.getByRole("button", { name: "Show all Productivity plugins" })
    ).toHaveFocus();
  });

  it("does not steal focus when a controlled expansion resolves after focus moved", async () => {
    const user = userEvent.setup();
    const onExpandedCategoryIdsChange = vi.fn();
    const category = {
      id: "productivity",
      name: "Productivity",
      plugins: [
        notionPlugin,
        linearPlugin,
        {
          id: "github",
          name: "GitHub",
          summary: "Work with repositories",
        },
        {
          id: "slack",
          name: "Slack",
          summary: "Collaborate with your team",
        },
      ],
    } satisfies PluginCategory;
    const { rerender } = render(
      <PluginCatalog
        categories={[category]}
        categoryPreviewCount={2}
        expandedCategoryIds={[]}
        onExpandedCategoryIdsChange={onExpandedCategoryIdsChange}
        onPluginOpen={vi.fn()}
      />
    );

    await user.click(
      screen.getByRole("button", {
        name: "Show all Productivity plugins",
      })
    );
    await user.click(screen.getByRole("textbox", { name: "Search plugins" }));

    rerender(
      <PluginCatalog
        categories={[category]}
        categoryPreviewCount={2}
        expandedCategoryIds={["productivity"]}
        onExpandedCategoryIdsChange={onExpandedCategoryIdsChange}
        onPluginOpen={vi.fn()}
      />
    );

    expect(screen.getByRole("textbox", { name: "Search plugins" })).toHaveFocus();
    expect(
      screen.getByRole("button", { name: "View GitHub plugin details" })
    ).not.toHaveFocus();
  });

  it("filters installed and listed plugins from the search field", async () => {
    const user = userEvent.setup();

    render(
      <PluginCatalog
        categories={[
          {
            id: "productivity",
            name: "Productivity",
            plugins: [
              linearPlugin,
              {
                id: "github",
                name: "GitHub",
                summary: "Work with repositories",
              },
            ],
          },
        ]}
        installedPlugins={[notionPlugin]}
      />
    );

    const searchInput = screen.getByRole("textbox", { name: "Search plugins" });

    await user.click(searchInput);

    expect(searchInput).toHaveFocus();

    await user.type(searchInput, "LINEAR");

    expect(screen.getByText("Linear")).toBeInTheDocument();
    expect(screen.queryByText("Notion")).not.toBeInTheDocument();
    expect(screen.queryByText("GitHub")).not.toBeInTheDocument();
    expect(screen.queryByText("Installed")).not.toBeInTheDocument();
  });

  it("does not expose installed plugins as installable category rows", () => {
    render(
      <PluginCatalog
        categories={[
          {
            id: "productivity",
            name: "Productivity",
            plugins: [notionPlugin, linearPlugin],
          },
        ]}
        installedPlugins={[notionPlugin]}
        onPluginInstall={vi.fn()}
      />
    );

    expect(screen.queryByRole("button", { name: "Add Notion" })).toBeNull();
    expect(screen.getAllByText("Notion")).toHaveLength(1);
    expect(screen.getByRole("button", { name: "Add Linear" })).toBeInTheDocument();
  });

  it("renders plugin detail resources and invokes its action callbacks", async () => {
    const user = userEvent.setup();
    const onBack = vi.fn();
    const onInstall = vi.fn();
    const onManageMcps = vi.fn();
    const plugin: PluginDefinition = {
      ...linearPlugin,
      description: "Connect issues, projects, and roadmaps to Comma.",
      mcps: [
        {
          id: "linear-mcp",
          name: "Linear MCP",
        },
      ],
      skills: [
        {
          id: "triage-issues",
          name: "Triage issues",
        },
      ],
    };

    render(
      <PluginDetail
        onBack={onBack}
        onInstall={onInstall}
        onManageMcps={onManageMcps}
        plugin={plugin}
      />
    );

    expect(
      screen.getByText("Connect issues, projects, and roadmaps to Comma.")
    ).toBeInTheDocument();
    expect(
      screen.getByRole("heading", { level: 1, name: "Linear" })
    ).toBeInTheDocument();
    expect(screen.getByRole("heading", { name: "Description" })).toBeInTheDocument();
    expect(screen.getByRole("heading", { name: "MCPs" })).toBeInTheDocument();
    expect(screen.getByText("Linear MCP")).toBeInTheDocument();
    expect(screen.getByRole("heading", { name: "Skills" })).toBeInTheDocument();
    expect(screen.getByText("Triage issues")).toBeInTheDocument();

    const addButton = screen.getByRole("button", { name: "Add to Comma Linear" });

    expect(addButton.closest("article")).not.toHaveClass("comma-plugin-list-item");

    await user.click(addButton);
    await user.click(screen.getByRole("button", { name: "Manage" }));
    await user.click(screen.getByRole("button", { name: "Back to plugins" }));

    expect(onInstall).toHaveBeenCalledOnce();
    expect(onInstall).toHaveBeenCalledWith(plugin);
    expect(onManageMcps).toHaveBeenCalledOnce();
    expect(onManageMcps).toHaveBeenCalledWith(plugin);
    expect(onBack).toHaveBeenCalledOnce();
  });

  it("renders the post-add actions without making the detail header hoverable", async () => {
    const user = userEvent.setup();
    const onTryInChat = vi.fn();
    const onUninstall = vi.fn();

    render(
      <PluginDetail
        installed
        onTryInChat={onTryInChat}
        onUninstall={onUninstall}
        plugin={linearPlugin}
      />
    );

    const uninstallButton = screen.getByRole("button", {
      name: "Uninstall Linear",
    });
    const tryInChatButton = screen.getByRole("button", {
      name: "Try in Chat Linear",
    });

    expect(uninstallButton.closest("article")).not.toHaveClass(
      "comma-plugin-list-item"
    );

    await user.click(uninstallButton);
    await user.click(tryInChatButton);

    expect(onUninstall).toHaveBeenCalledOnce();
    expect(onUninstall).toHaveBeenCalledWith(linearPlugin);
    expect(onTryInChat).toHaveBeenCalledOnce();
    expect(onTryInChat).toHaveBeenCalledWith(linearPlugin);
  });

  it("reports keyboard-triggered detail opens", async () => {
    const user = userEvent.setup();
    const onOpen = vi.fn();

    render(<PluginListItem onOpen={onOpen} plugin={linearPlugin} />);

    await user.tab();
    expect(
      screen.getByRole("button", {
        name: "View Linear plugin details",
      })
    ).toHaveFocus();

    await user.keyboard("{Enter}");

    expect(onOpen).toHaveBeenCalledOnce();
    expect(onOpen).toHaveBeenCalledWith(linearPlugin, "keyboard");
  });

  it("adds an MCPs tab, cycles tabs with arrow keys, and notifies search changes on it", async () => {
    const user = userEvent.setup();
    const onSearchQueryChange = vi.fn();
    render(
      <PluginCatalog
        categories={[
          { id: "productivity", name: "Productivity", plugins: [linearPlugin] },
        ]}
        installedPlugins={[notionPlugin]}
        mcps={<div data-testid="mcps-panel">all-mcps</div>}
        onSearchQueryChange={onSearchQueryChange}
        skills={[{ id: "s1", name: "Skill One" }]}
      />
    );

    const pluginsTab = screen.getByRole("tab", { name: "Plugins" });
    const skillsTab = screen.getByRole("tab", { name: "Skills" });
    const mcpsTab = screen.getByRole("tab", { name: "MCPs" });
    expect(pluginsTab).toHaveAttribute("aria-selected", "true");
    expect(screen.queryByTestId("mcps-panel")).toBeNull();

    pluginsTab.focus();
    await user.keyboard("{ArrowRight}");
    expect(skillsTab).toHaveAttribute("aria-selected", "true");
    await user.keyboard("{ArrowRight}");
    expect(mcpsTab).toHaveAttribute("aria-selected", "true");
    expect(screen.getByTestId("mcps-panel")).toHaveTextContent("all-mcps");

    await user.type(
      screen.getByRole("textbox", { name: "Search MCP servers" }),
      "mobbin"
    );
    expect(onSearchQueryChange).toHaveBeenLastCalledWith("mobbin");

    mcpsTab.focus();
    await user.keyboard("{ArrowRight}");
    expect(pluginsTab).toHaveAttribute("aria-selected", "true");
  });

  it("renders installed plugins in a horizontal strip with a View all trigger and list page", async () => {
    const user = userEvent.setup();
    const onViewAllInstalled = vi.fn();
    const onPluginOpen = vi.fn();
    const onBack = vi.fn();

    const { unmount } = render(
      <PluginCatalog
        categories={[]}
        installedPlugins={[notionPlugin, linearPlugin]}
        onPluginOpen={onPluginOpen}
        onViewAllInstalled={onViewAllInstalled}
      />
    );

    expect(
      document.querySelector('[data-slot="plugin-installed-strip"]')
    ).not.toBeNull();
    await user.click(
      screen.getByRole("button", { name: "View all installed plugins" })
    );
    expect(onViewAllInstalled).toHaveBeenCalledTimes(1);
    unmount();

    render(
      <PluginInstalledList
        onBack={onBack}
        onPluginOpen={onPluginOpen}
        plugins={[notionPlugin, linearPlugin]}
      />
    );

    expect(screen.getByRole("heading", { level: 1, name: "Installed" })).toBeVisible();
    await user.type(screen.getByRole("textbox", { name: "Search plugins" }), "Linear");
    expect(screen.queryByText("Notion")).toBeNull();
    await user.click(
      screen.getByRole("button", { name: "View Linear plugin details" })
    );
    expect(onPluginOpen).toHaveBeenCalledWith(linearPlugin, "pointer");

    await user.click(screen.getByRole("button", { name: "Back to plugins" }));
    expect(onBack).toHaveBeenCalledTimes(1);
  });
});

describe("SkillFileSource", () => {
  it("draws line numbers outside the text and names the language from the file name", () => {
    const view = render(
      <SkillFileSource path="scripts/Makefile" text={"all:\n\tmake"} />
    );
    const lines = screen.getAllByRole("listitem");
    expect(lines[1]!.querySelector("[data-line]")).toHaveAttribute("data-line", "2");
    expect(view.container).toHaveTextContent(/^all:\s*make$/);
    expect(highlightInWorker).toHaveBeenLastCalledWith(
      "all:\n\tmake",
      "makefile",
      "vitesse-light"
    );

    view.rerender(<SkillFileSource path="foo.constructor" text="x" />);
    expect(highlightInWorker).toHaveBeenLastCalledWith(
      "x",
      "constructor",
      "vitesse-light"
    );
  });
});
