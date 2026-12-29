import { CommaI18nProvider } from "@comma/i18n/react";
import { fireEvent, render, screen, within } from "@comma/test-utils/render";
import { describe, expect, it, vi } from "vitest";
import { useRef } from "react";
import {
  CommaWebClientSettingsProvider,
  readWebCommaClientSettings,
} from "../../../commaClientSettings";
import { HomeSpaceMenu } from "../HomeSpaceMenu";
import { SpaceIconPicker, SpaceIconPickerPopover } from "../HomeSpacePanes";
import { HomeSpaces } from "../HomeSpaces";
import { createMemoryHomeLayout } from "../homeLayoutAdapter";
import { emptyHomeLayout, type HomeSpaceRecord } from "../homeLayoutModel";
import {
  filterSpaceEmojis,
  filterSpaceIcons,
  isSpaceEmoji,
  SpaceIcon,
  spaceEmojiEntries,
  spaceIconNames,
  spaceIcons,
} from "../spaceIcons";
import { filledSpaceIcons } from "../spaceIconsFilled";

const paths = (node: Element) =>
  [...node.querySelectorAll("path")].map((path) => path.getAttribute("d"));

describe("SpaceIconPicker & SpaceIcon", () => {
  it("exposes 400 curated icons and curated emojis with English and Chinese search", () => {
    expect(spaceIconNames).toHaveLength(400);
    expect(spaceEmojiEntries.length).toBeGreaterThanOrEqual(120);
    expect(spaceEmojiEntries.length).toBeLessThanOrEqual(160);
    expect(filterSpaceIcons("rocket").some((e) => e.key === "rocket")).toBe(true);
    expect(filterSpaceIcons("火箭").some((e) => e.key === "rocket")).toBe(true);
    expect(filterSpaceEmojis("rocket").some((e) => e.emoji === "🚀")).toBe(true);
    expect(filterSpaceEmojis("咖啡").some((e) => e.emoji === "☕")).toBe(true);
    expect(isSpaceEmoji("🚀")).toBe(true);
    expect(isSpaceEmoji("rocket")).toBe(false);
    expect(isSpaceEmoji("unknown-ascii")).toBe(false);
  });

  it("renders emoji glyphs directly instead of falling back to placeholder", () => {
    const { container } = render(<SpaceIcon icon="🚀" isDefault={false} />);
    expect(container.textContent).toBe("🚀");
    expect(container.querySelector("svg")).toBeNull();

    const { container: fallback } = render(
      <SpaceIcon icon="unknown-ascii" isDefault={false} />
    );
    expect(fallback.querySelector("svg")).not.toBeNull();
  });

  it("filters icons, switches to Emoji tab, and persists selected emoji", () => {
    const onChange = vi.fn();
    render(
      <CommaI18nProvider locale="en">
        <SpaceIconPicker icon="star" onChange={onChange} />
      </CommaI18nProvider>
    );

    fireEvent.click(screen.getByRole("button", { name: "Space icon" }));
    const dialog = screen.getByRole("dialog", { name: "Space icon" });

    // All 400 icons are listed initially
    const initialButtons = within(dialog)
      .getAllByRole("button")
      .filter((btn) => btn.hasAttribute("aria-pressed"));
    expect(initialButtons).toHaveLength(400);

    // Search filters icons
    const searchInput = within(dialog).getByRole("textbox", { name: "Search…" });
    fireEvent.change(searchInput, { target: { value: "rocket" } });
    expect(within(dialog).getByRole("button", { name: "rocket" })).toBeInTheDocument();
    expect(within(dialog).queryByRole("button", { name: "home" })).toBeNull();

    // Switch to Emoji tab and select 🚀
    fireEvent.click(within(dialog).getByRole("tab", { name: "Emoji" }));
    const rocketEmoji = within(dialog).getByRole("button", { name: "🚀" });
    fireEvent.click(rocketEmoji);
    expect(onChange).toHaveBeenCalledWith("🚀");
  });

  it("fills every Space's icon from the picker, keeps the preference, and leaves emoji alone", () => {
    render(
      <CommaI18nProvider locale="en">
        <CommaWebClientSettingsProvider>
          <SpaceIconPicker icon="star" onChange={vi.fn()} />
          <span data-testid="elsewhere">
            <SpaceIcon icon="star" isDefault={false} />
          </span>
        </CommaWebClientSettingsProvider>
      </CommaI18nProvider>
    );
    const elsewhere = screen.getByTestId("elsewhere");
    const outline = paths(elsewhere);

    fireEvent.click(screen.getByRole("button", { name: "Space icon" }));
    const dialog = screen.getByRole("dialog", { name: "Space icon" });
    const icon = (name: string) => within(dialog).getByRole("button", { name });
    const strokesAlone = paths(icon("wifi"));
    expect(icon("Filled icons")).toHaveAttribute("aria-pressed", "false");

    fireEvent.click(icon("Filled icons"));
    expect(icon("Filled icons")).toHaveAttribute("aria-pressed", "true");
    expect(paths(elsewhere)).not.toEqual(outline);
    expect(paths(icon("star"))).toEqual(paths(elsewhere));
    expect(paths(icon("wifi"))).toEqual(strokesAlone);
    expect(readWebCommaClientSettings().spaceIconsFilled).toBe(true);

    fireEvent.click(within(dialog).getByRole("tab", { name: "Emoji" }));
    expect(icon("Filled icons")).toBeDisabled();
    fireEvent.click(within(dialog).getByRole("tab", { name: "Icons" }));
    fireEvent.click(icon("Filled icons"));
    expect(paths(elsewhere)).toEqual(outline);
  });

  it("exposes Change icon… in HomeSpaceMenu for default and custom Spaces", () => {
    const changeIcon = vi.fn();
    const defaultSpace: HomeSpaceRecord = {
      id: "home",
      name: "",
      isDefault: true,
    };
    const customSpace: HomeSpaceRecord = {
      id: "trip",
      name: "Kyoto trip",
      icon: "airplane",
      isDefault: false,
    };

    for (const space of [defaultSpace, customSpace]) {
      changeIcon.mockClear();
      const trigger = document.createElement("button");
      document.body.append(trigger);
      const { unmount } = render(
        <CommaI18nProvider locale="en">
          <HomeSpaceMenu
            actions={{
              edit: vi.fn(),
              theme: vi.fn(),
              changeIcon,
              rename: vi.fn(),
              deleteSpace: vi.fn(),
              resize: vi.fn(),
              send: vi.fn(),
              remove: vi.fn(),
            }}
            editing={undefined}
            isOpen
            onOpenChange={vi.fn()}
            spaces={[defaultSpace, customSpace]}
            state={{
              target: { kind: "space", space, bare: true },
              trigger: { current: trigger },
              offsets: null,
            }}
          />
        </CommaI18nProvider>
      );

      const item = screen.getByRole("menuitem", { name: "Change icon…" });
      expect(item).toBeInTheDocument();
      fireEvent.click(item);
      unmount();
      trigger.remove();
    }
  });

  it("highlights current icon in SpaceIconPickerPopover and closes on Escape without side effects", () => {
    const onChange = vi.fn();
    const onOpenChange = vi.fn();
    function Harness() {
      const ref = useRef<HTMLButtonElement>(null);
      return (
        <CommaI18nProvider locale="en">
          <button ref={ref} type="button">
            Anchor
          </button>
          <SpaceIconPickerPopover
            icon="airplane"
            isOpen
            onChange={onChange}
            onOpenChange={onOpenChange}
            triggerRef={ref}
          />
        </CommaI18nProvider>
      );
    }

    render(<Harness />);
    const dialog = screen.getByRole("dialog", { name: "Space icon" });
    expect(within(dialog).getByRole("button", { name: "airplane" })).toHaveAttribute(
      "aria-pressed",
      "true"
    );
    fireEvent.keyDown(dialog, { key: "Escape" });
    expect(onChange).not.toHaveBeenCalled();
    expect(onOpenChange).toHaveBeenCalledWith(false);
  });

  it("renders the trailing 1x1 New widget card in an empty Space", () => {
    const layout = createMemoryHomeLayout({
      ...emptyHomeLayout,
      spaces: [
        { id: "home", name: "", isDefault: true },
        { id: "trip", name: "Kyoto trip", icon: "airplane", isDefault: false },
      ],
      activeSpaceId: "trip",
      widgets: [],
    });

    render(
      <CommaI18nProvider locale="en">
        <HomeSpaces
          active
          date="Monday, Dec 28"
          decide={{
            label: "All clear",
            title: "All clear",
            open: false,
            view: null,
            onOpen: undefined,
            onClose: vi.fn(),
          }}
          draftKey="test-empty-space"
          greeting="Good morning"
          layout={layout}
          loops={[]}
          onAsk={vi.fn()}
          strip={null}
          viewOf={() => undefined}
        />
      </CommaI18nProvider>
    );

    const add = screen.getByTestId("home-widget-new");
    expect(add).toBeInTheDocument();
    expect(add).toHaveTextContent("New widget");
  });

  it("exposes 400 unique base icons with >= 350 filled variants", () => {
    const names = Object.keys(spaceIcons);
    expect(names).toHaveLength(400);
    expect(new Set(names).size).toBe(400);
    expect(Object.keys(filledSpaceIcons).length).toBeGreaterThanOrEqual(350);
  });
});
