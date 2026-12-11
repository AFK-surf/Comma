# Settings

## Ownership

`@comma/ui` owns the complete settings surface: navigation, category icons,
search, empty states, setting rows, and controls. Product clients provide a
localized registry plus values and callbacks. They must not rebuild settings
markup or styling.

## Registry shape

Create one registry with `createSettingsRegistry`:

```tsx
const registry = createSettingsRegistry({
  groups: [
    {
      id: "application",
      label: "Application",
      categories: [
        {
          id: "general",
          icon: "general",
          label: "General",
          sections: [
            {
              id: "general.behavior",
              title: "Behavior",
              items: [
                {
                  id: "app.launch-at-login",
                  title: "Launch Comma at login",
                  description: "Automatically start Comma when you sign in.",
                  keywords: ["startup", "boot"],
                  control: { type: "toggle", checked, onChange },
                },
              ],
            },
          ],
        },
      ],
    },
  ],
});
```

- IDs are stable product identifiers. Never localize or reuse them.
- Provider rows may supply a decorative `icon`. Keep `title` as plain text for
  accessibility and search. Use a `menu` control for secondary account actions.
- Use `integration` for a service card with a status badge, labeled account facts,
  and a short scope/setup note. Status comes from product state, not visual inference.
  Detail actions are callbacks owned by the client.
- Use `status` on a plain row for the state of the thing that row is about, for
  example a computer's reachability or an agent's readiness. It shows in the
  trailing edge beside the controls. It is a report, never a control. An action
  on that state is a `control`.
- A `menu` control with an `icon` renders an icon-only trigger named by its
  `label`. Use it for a row's own overflow actions (rename, delete) so the menu
  does not compete with the setting's control. Keep the labeled button for a
  menu that is the row's primary instrument.
- A row whose control is already a picker puts its overflow menu in `overflow`
  instead: the icon menu stands before the controls, so their trailing edges
  line up down the card. It shows on row hover, focus or while open, and always
  on touch. Hidden, it takes no press and keeps its place.
- Give actionable account details an `actionLabel` to describe their action in a
  tooltip and accessible name. The value stays visible.
- Visible copy is localized before registry creation.
- Every setting is searchable automatically by group, category, section,
  title, and description. `keywords` adds localized synonyms. It does not
  replace useful visible copy.
- Search results stay in the sidebar and are grouped by their original category
  and section. Results use the same regular text weight as navigation items.
  The active settings panel does not change until the user selects a result.
  Selection opens its category and focuses the exact setting row.
- Prefer the data controls (`toggle`, `dropdown`, `segmented`, `button`, `menu`,
  `shortcut`, `keybinding`, `keycaps`).
  `shortcut` records Side Chat-style modifier+letter bindings.
  `keybinding` records general app bindings (chords or sequences, max three
  keycaps).
  `keycaps` displays a fixed, non-editable shortcut.
  `custom` is an escape hatch for a genuinely new interaction and should
  normally become a shared control before a second use.
- Use section `titleAction` for list actions. The shared header wraps its title
  and actions when the panel is narrow. Use `onPressTitle` to open row details
  and `density: "compact"` for resource rows with 15px vertical padding.
- A list's Add action is `SettingsAddButton` (compact, with a plus) in the
  section's or page's `titleAction`. An empty list says so in one line. Where
  the reader must know what the list is for before adding to it (Model & API's
  profiles), the empty list is one row that says so and holds the only Add
  button.
- A row that opens its subject's page sets `onOpen`. It keeps the native row
  height and rule, shows its `icon` in the 32px list tile, its `status` as a dot
  and a word, and ends in a chevron. On a narrow card its status and
  `controlLeading` move under its name. The Devices list draws the same row.
- A section of choices to pick from (a provider to add) sets `tiles` and no
  `items`: one card each, two to a line where there is room, with an optional
  `hint` under the name.
- Category-level `titleAction` renders opposite the panel title (space-between)
  for actions that apply to the whole category, such as “Reset all to defaults”.
- A category's `description` is one plain line under its title that says what
  the page is for, without engineering terms. Devices passes the same line to
  `DeviceSettings`, in the same type and place.
- A category of repeating subjects (one card per computer or per account) is
  still `sections`: one section per subject, its identity row first and its
  settings under it. Keep such a category on the standard rows so it stays
  searchable. Do not build a page of its own with its own list, selection and
  scroll regions.
- A `dropdown` over hundreds of options, such as installed fonts, sets
  `virtualized` with `width: "fixed"`. Only the rows in view mount, and the
  list must be flat. Give an item `fontFamily` to show its label in that face.
  Set `loading` while options still arrive, and start that read from
  `onOpenChange`.
- Use a row's `action` for a labelled button on the setting itself, such as
  Restart for a choice that applies when the app next starts. It sits before
  the control at the same height, radius, border and text size as the row's
  dropdown. Say what waits in the row's `description`.
- A row's `description` shows at most two lines. A row the reader must read
  whole, such as one that says what a feature reads, keeps or sends, sets
  `wholeDescription`: its description then shows at any length, and a word
  longer than the line, such as a folder's path, breaks inside the row.
- Use a row's `content` for full-width content that belongs to that setting,
  such as a live preview under its switch. Pass `null` while it is hidden, so
  the slot folds open and shut instead of jumping the page.
- Use `SettingsSliderField` for a number a row's `content` sets with a slider.
  Pass the saved value, its range and default, the localized label, reset label
  and spoken value, and `onValueCommit`. It writes once a drag is released or
  arrow keys stop. Give it `onPaint` to preview the value on each frame of a
  drag or glide without a render.
- Use `NotchWidthSetting` as the Notch row's `content`. Pass the saved width,
  its range and default, and `onValueCommit`. Its `SettingsSliderField` drives
  the preview. Pass `onPreview` to offer showing that width once on the real
  Notch.
- A `model-menu` groups models by maker. Give models a `section` to head runs
  of them, such as model families, inside the maker's menu. The trigger shows
  the chosen model's maker mark, or the `icon` of a chosen top-level item.
- Use `ModelPicker` in a custom row to choose what an Agent runs: models grouped
  by family, the thinking effort beside them, and the account (automatic or one
  profile) in a side panel. A new model waits for its effort. An effort or account is saved at once. The client passes
  localized labels, the models and the accounts that serve each model. Turn
  off `chooseAccount` for a model that runs on its own sign-in.
- The actions over a page or a section on Devices and its compute pages (Add
  device, Check again, View screen, Check status) take
  `deviceSettingsButtonClassName` with `size="sm"`: the 28px button with 12px
  text that Drive's Transfer uses. A row's own control (Access, Rename, Delete)
  is the native row control (`SettingsControlView`), as on every settings page.
  Overflow menus take `deviceSettingsMenuClassName`. Text links on these pages
  use 12px text.
- Use `CreatedSecretPanel` to show a just-minted credential once: its plaintext,
  an optional example command, copy actions and a dismiss action. Pass localized
  labels and stable test ids. Do not rebuild this panel in a client.
- Keep persistence, native capabilities, and server calls outside `@comma/ui`.
  Pass their current values and callbacks into the registry.

## Second-level pages

Every second-level page (`SettingsDetailView`, and the Devices pages through
`DeviceSettingsDetail`) uses the settings panel's column: cards on the
`--spacing-xl` gutter, and the back link, title, section headers and row text one
`--spacing-xl` further in. Both render `SettingsDetailHeader`.

- The head is the way back, the subject's mark, its name, its `status` (a dot and
  a word beside the name) and what it is. The name is a step under a category
  title (15px on a 20px line, over a 12px line), so the two lines fill the 40px
  mark. One action on the subject as a whole
  (Check now, View screen) is its `titleAction`. Do not repeat the state in a
  card of its own.
- What needs the reader first (an expired sign-in, a computer that cannot run
  Tasks) is a `SettingsBanner` with the one action that fixes it. A page with a
  banner does not also show that state beside the name.
- Facts few readers need (hardware, identifiers, limits, diagnostics) go in one
  `SettingsDisclosure` at the end of the page, closed. Do not use a bare
  `<details>`.

## Devices pages

The Devices list is one card: this computer first, then the others online, the
Cloud VM, any retired external workers or workloads that need user recovery,
and the offline computers last. Healthy system-managed Shells and Services stay
out of the Devices list. A row that needs the person shows the whole sentence
under its name and "Needs attention" at its trailing edge.

A device's page has this order: the head (name and connection state), the
banner (what keeps it from Tasks), Access as one row, Coding agents (installed
state and version; Check again appears only when a check failed), what it hosts
(the sandbox), Manage (rename, remove), and the closed Device details (how this
app reaches it, hardware, identity). When a workload surfaces for recovery or
cleanup, its page keeps only Manage (rename, delete) and any recovery banner.

Add device leads with the install command on one line that scrolls sideways.
Other ways in (a Linux server, a Comma device) stay folded under More options.
Ask Router shows only where a Router can be asked.

## Rendering

A row renders again only when its item changes. The client can rebuild the
registry on every render. A change in one row does not render the other rows,
the sidebar, or the dialog frame.

- Text, values, flags, and lists compare by value. Elements compare by type,
  key, and props.
- Callbacks in item data can be new functions on every render. A row calls the
  callback of the latest item when the event occurs, so the callback can use
  the current state of the client.
- Callbacks in element props compare by identity, because the component keeps
  the callback that it rendered with. An element with an inline callback
  renders its row each time. This is correct but slower.
- A component in a row that reads state outside its props must subscribe to
  that state (context or a store). The row does not render again to refresh it.

Use `SettingsPage` for product settings. Lower-level `SettingsSidebar` and
`SettingsPanel` exports exist for Storybook and focused composition tests, not
for rebuilding the product page in a client.

Settings is already a modal surface. Put a surface the reader works through
(a form of several fields, a choice between routes) in `detail`, the
second-level page, not in a dialog stacked on the panel. One question the
reader answers and leaves (a single field, a yes/no) keeps the dialog shape.
Mount it through the category's `overlay`, which stays put whichever view is
showing.
