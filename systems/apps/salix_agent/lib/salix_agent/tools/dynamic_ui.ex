defmodule SalixAgent.Tools.DynamicUI do
  @moduledoc "Agent-authored, immutable Conversation UI attachments."
  require Logger
  alias SalixAgent.HomeSpaces
  alias SalixAgent.StorageAuthorization
  alias SalixAgent.Tools.DynamicUI.Level4
  alias SalixStore.DynamicUIView
  alias SalixStore.IntelligentUI
  alias SalixStore.IntelligentUI.Compiler
  @limit 256 * 1024
  # The data contract of the client card templates (comma.card), generated from
  # clients/packages/chat-contract/src/dynamic-ui/cardContract.ts: a JSON Schema
  # per kind for the data check, and the manual lines that list the same fields.
  @card_contract_path Path.expand("../../../priv/dynamic_ui/card-contract.json", __DIR__)
  @external_resource @card_contract_path
  @card_contract @card_contract_path |> File.read!() |> Jason.decode!()
  @card_kinds @card_contract["kinds"] |> Map.keys() |> Enum.sort()
  @card_schemas Map.new(@card_contract["kinds"], fn {kind, schema} ->
                  {kind, ExJsonSchema.Schema.resolve(schema)}
                end)
  @levels @card_contract["levels"]
  # The highest level a legacy html/script widget can need: its card kinds and
  # features. A level that adds only view tree features does not raise it, so a
  # client that predates the view tree still shows every legacy widget.
  @legacy_level Enum.max(
                  [@levels["base"]] ++
                    Map.values(@levels["kinds"]) ++
                    Map.values(Map.drop(@levels["features"], ["viewTree", "viewWidget"]))
                )
  # comma.card sends its data in one Worker message, and the client stops a
  # widget whose message passes 32 KiB; this leaves room for the call's id,
  # kind and variant.
  @card_data_limit 31 * 1024

  # When an answer takes the form of a view. Router and Worker prompts and the
  # Worker manual share this text, so every role applies one policy.
  @when_to_show """
  Decide by the content, not by whether the user asks for a card. Check every answer before sending it: if the draft has a table, bullets, numbered steps, bold labels or several figures, build the view instead. Everyday knowledge questions and short answers count:
  - "A or B", "what is the difference", recommendations, results, places, products, updates: items side by side;
  - metrics, prices, trends, breakdowns, progress: figures and charts;
  - "how do I", recipes, plans, schedules, forecasts, timelines: ordered steps or times;
  - "how or why does it work", "what is it made of": a diagram (svg or chart), with controls where a variable matters;
  - converters, calculators, simulators, checklists: working controls.
  Do not offer a card or ask first.
  A blocking choice is a `question` block, never view controls: `{"type":"question","prompt":"...","choices":[{"label":"...","description":"...","recommended":true}]}` (at most one recommended, first).
  Text only: small talk, a single fact or yes/no, brief opening, progress, or routine proactive notices, open questions, code, prose to copy (drafts, translations), missing data, and users who ask for text.
  """

  # The first paragraph is the summary every Worker prompt shows, so it names
  # the card kinds: a Worker that never opens help still knows they exist.
  @intro_cir """
  The default form of a structured, visual or interactive answer: native Comma UI. Author restricted JSX `code` (compiled to CIR v1: `useData`, `useState`, `useClock`, and L1 components Surface, Inset, Stack, Row, Grid, Divider, Match, Text, Metric, Badge, Progress, Gauge, Kv, Table, List, Item, Chart, RangeBar, Clock, Svg, Media, LinkCard, Diff, Tabs, Collapse, Slider, Stepper, Segmented, Toggle, Input, Button) with optional `data` (<= 64 KiB), or a declarative `view` tree with optional `state`. Legacy `html`/`script` writes are frozen. The result of a Loop, a Schedule, or a custom Home widget is always one view laid out for each tile size with `$size`; help lists the layouts.
  """

  @intro_view_only """
  The default form of a structured, visual or interactive answer: a native declarative `view` tree with optional `state` and `summary`. Legacy `html`/`script` writes are frozen. The result of a Loop, a Schedule, or a custom Home widget is always one view laid out for each tile size with `$size`; help lists the layouts.
  """

  @details """

  Returns a content block for delivery through the Task result path.
  Widgets can present, compute, and filter data locally, but cannot fetch data or perform business actions.
  No credentials or private data in external resource URLs. Help lists each node type, card kind, and the SDK.
  """

  @presentation """
  ## Presentation

  #{@when_to_show}\
  The original user's format choice governs.
  A list of the user's own to-dos is a checklist view or card, not Markdown checkboxes. An item can carry actions that propose adding it to the user's calendar, reminders or Routine, such as {label: "加到日历", prompt: "把「…」加到我的日历，11/5 16:00"}; the prompt names the item, its time and its source, so the Router can do it once the user sends it.
  The source and observation time stand in the visible widget as one short line (source and observedAt on a view's surface or a card; widget-meta or small in custom HTML) and in the fallback summary. In a widget of several cards, one card carries that line.
  Observation times are ISO times; the widget shows them in the viewer's time zone.
  The widget owns its detailed data and holds no other prose: how the data was queried, what a metric counts and what it leaves out, and caveats are not widget text. Accompanying text supplies a short conclusion and the necessary caveats in a sentence or two, rather than duplicate rows.
  Creation is part of the existing Task. Rejected input permits one repair attempt before a text result.
  Creation does not deliver the result. The returned content block belongs in the Task Message.
  Updates are new messages replying to the earlier widget in the same Conversation.

  ## Execution and resources

  JavaScript runs in an isolated Worker through the comma SDK, not in the iframe DOM.
  No fetch, XMLHttpRequest, WebSocket, filesystem, native bridge, business-tool access, importScripts, inline handlers, nested frames, or navigation.
  HTTPS images, stylesheets, fonts, and Worker-compatible CDN scripts are allowed presentation resources.
  Resource URLs must not contain secrets or private data. External scripts load before the authored script.
  Element, attribute, and SDK signatures are defined in the input schema.

  comma.request proposes a request that the user must send. It cannot execute actions.
  Countdown displays depend on an existing reminder. Opening a widget must not create or recreate one.
  """

  # The registry has no Group, so it holds what a Group without Home Spaces
  # reads. `describe/3` puts a Home Group's texts in its disclosure.
  def defs do
    [
      {"ui.create", description(false), &__MODULE__.create/2,
       SalixAgent.Tools.AsyncPolicy.normal_tool_auto_wait_seconds(),
       roles: ["router", "worker"], safety: "write"}
    ]
  end

  @doc "The tool's description, for a Group with Home Spaces (`home?`) or without."
  def description(home?, intelligent_ui? \\ IntelligentUI.enabled?()),
    do: String.trim(opening(home?, intelligent_ui?))

  defp opening(true, true), do: @intro_cir <> @details
  defp opening(true, false), do: @intro_view_only <> @details
  defp opening(false, true), do: @intro_cir <> @details
  defp opening(false, false), do: Level4.intro(@card_kinds) <> @details

  @doc "The disclosure candidate of `ui.create` as `role` reads it in this Group."
  def describe(%{"name" => "ui.create", "__source__" => :registry} = candidate, role, ctx) do
    home? = HomeSpaces.enabled?(ctx)
    intelligent_ui? = IntelligentUI.enabled?(ctx)

    texts =
      if role == "router" do
        %{
          "summary" => router_summary(intelligent_ui?),
          "manual" => router_manual(home?, intelligent_ui?),
          "input_schema" => router_schema(home?, intelligent_ui?)
        }
      else
        [summary | _] = String.split(description(home?, intelligent_ui?), "\n\n", parts: 2)

        %{
          "summary" => summary,
          "manual" => manual(home?, intelligent_ui?),
          "input_schema" => schema(home?, intelligent_ui?)
        }
      end

    Map.merge(candidate, texts)
  end

  def describe(candidate, _role, _ctx), do: candidate

  @doc "Which answers are a view and which stay text, for the Router and Worker prompts."
  def when_to_show, do: String.trim(@when_to_show)

  def router_summary(intelligent_ui? \\ IntelligentUI.enabled?())

  def router_summary(true) do
    "The default form of a structured, visual or interactive Comma answer: native Intelligent UI (`code` restricted JSX + optional `data`, or declarative `view` + `state`, plus `summary`)."
  end

  def router_summary(false) do
    "The default form of a structured, visual or interactive Comma answer: a declarative `view` tree with optional `state` and `summary`."
  end

  def router_schema(home? \\ false, intelligent_ui? \\ IntelligentUI.enabled?()) do
    base_props = %{
      "view" => %{
        "type" => "object",
        "description" => view_description("router", home?)
      },
      "state" => %{
        "type" => "object",
        "description" =>
          "Optional initial flat JSON object of scalar values (string, number, boolean, null; <= 128 keys, <= 32 KiB) for declarative `view` interactivity."
      },
      "summary" => %{
        "type" => "string",
        "description" => "Standalone plain-text answer, at most 4000 characters."
      },
      "previous_ui_ref" => %{
        "type" => ["string", "null"],
        "description" =>
          "Optional prior ui_ref for provenance. It grants no access. Use message reply IDs for the visible version chain."
      }
    }

    base_props =
      if intelligent_ui? do
        Map.merge(base_props, %{
          "code" => %{
            "type" => "string",
            "description" =>
              "Restricted L1 JSX source (<= 64 KiB) compiled to CIR v1 (`version: 6, format: \"cir/1\"`). Supports `const data = useData({...})`, `const [slot, setSlot] = useState(init, { persist?: true })`, `const now = useClock(\"1s\"|\"1m\")`, acyclic derived `const`, and L1 components (Surface, Inset, Stack, Row, Grid, Text, Metric, Badge, Progress, Gauge, Kv, Table, List, Item, Chart, RangeBar, Clock, Svg, Media, LinkCard, Diff, Tabs, Collapse, Slider, Stepper, Segmented, Toggle, Input, Button, Match). For Home widgets, adapt all three tile sizes with `<Match small={...} medium={...} large={...} default={...}>`: `small` (1x1) shows one focus (<=2 metrics, <=4 list items, <=1 action; enforced when `pin` is set), `medium` (2x1) shows a core summary of 2-3 metrics or metric+trend (advisory <=4 metrics, <=6 list items, <=2 actions), and `large` (2x2) shows overview + focus + 1-2 lists (advisory <=6 metrics, <=12 list items, <=4 actions). Zero raw HTML/CSS."
          },
          "data" => %{
            "type" => "object",
            "description" =>
              "Optional JSON data object (<= 64 KiB) bound to `useData(...)` when authoring restricted JSX `code`. Enables bound Loops to do zero-LLM data-only refreshes via Loop capability `home.widget.refresh`."
          }
        })
      else
        base_props
      end

    properties = if home?, do: Map.put(base_props, "pin", pin_schema()), else: base_props

    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => if(intelligent_ui?, do: ["summary"], else: ["summary", "view"]),
      "properties" => properties
    }
  end

  defp pin_schema do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "description" =>
        "Optional Home Widget pin configuration. Atomically registers the view and pins, fills, or replaces the Home Widget in this same call (skipping a second home.widget.pin round-trip).",
      "properties" => %{
        "widget_id" => %{
          "type" => "string",
          "description" =>
            "Existing working placeholder or pinned non-builtin HomeWidget ID to fill or replace in place (preserves locked space_id, size, col, and sort_order)."
        },
        "target_widget_id" => %{
          "type" => "string",
          "description" =>
            "Alias for widget_id: existing working placeholder or pinned non-builtin HomeWidget ID to fill or replace in place."
        },
        "space_id" => %{
          "type" => "string",
          "description" => "Target HomeSpace ID. Omit to use the default HomeSpace."
        },
        "space_name" => %{
          "type" => "string",
          "description" =>
            "Optional HomeSpace name when space_id is unknown; creates the HomeSpace if it does not exist."
        },
        "title" => %{
          "type" => "string",
          "description" => "Widget title (derived from view if omitted)."
        },
        "icon" => %{"type" => "string", "description" => "Optional Comma icon key."},
        "size" => %{
          "type" => "string",
          "enum" => ["small", "medium", "large"],
          "description" =>
            "Initial Home tile size: \"small\" (1x1, single focus: 1 metric/progress; hard budget <=2 metrics, <=4 list items, <=1 action), \"medium\" (2x1, core summary: 2-3 metrics or metric+trend; advisory budget <=4 metrics, <=6 list items, <=2 actions), or \"large\" (2x2, overview + focus + 1-2 lists; advisory budget <=6 metrics, <=12 list items, <=4 actions). Default \"small\"."
        },
        "loop_id" => %{
          "type" => "string",
          "description" => "Optional Loop ID for automatic in-place refresh."
        },
        "schedule_id" => %{
          "type" => "string",
          "description" => "Optional Schedule ID for automatic in-place refresh."
        },
        "owns_source" => %{
          "type" => "boolean",
          "description" =>
            "Assert true when the bound Loop/Schedule was created with target_widget_id exclusively for this widget."
        },
        "base_view_rev" => %{
          "type" => "integer",
          "description" =>
            "Expected view_rev when replacing an existing widget in place (prevents overwriting concurrent edits)."
        }
      }
    }
  end

  @views_manual """

  ## Views

  A `view` tree is the default for every new widget. Comma draws each node natively, with its
  own type, spacing and colour: quiet neutrals, figures in ink, and colour where it says something. Compose a
  few nodes; do not restyle them. State keys hold scalars; `{expr}` reads them in any text.
  Pass `view` and `summary` directly as `params` (never wrap in `{tool, params}`). A view takes no `data`: write the values in the nodes or in `state`. Every gap is a word, xs, sm, md or lg, never a number.
  A `badge` field is a short plain string; only the badge node takes a label object. Quiet text is `muted: true`, not a tone.
  Every `tone` is one of neutral, brand, info, success, warning, error, and no other word. info is under way, success
  done or healthy, warning needs care, error failed or late, brand the one thing to look at.
  Every `status` is one of done, active, waiting, failed, todo: where a thing stands, drawn as its own coloured glyph.
  Give it to whatever has a state instead of a dot or a word in the title; it brings its tone with it.
  - surface {title?, icon?, subtitle?, meta?, badge?, status?, people?, tone?, source?, observedAt?,
    density? compact|comfortable, children}: the one frame, always on a plain ground. Do not nest surfaces.
  - inset {gap?, children}: a sub-card on the surface, for one thing with its own title and facts, or for equal
    tiles in a grid. Its title is a `label` text at its top. Do not nest insets or wrap a whole surface in one.
  - stack {gap?, align? start|center|end|stretch, children}, row {gap?, align? start|center|end,
    justify? start|between|end, wrap?, children}, grid {cols 1..4, gap?, children}, divider.
  - text {text, role? title|heading|body|caption|label|mono, tone?, muted?, bold?, lines? 1..6, emphasis? [phrase]}:
    `label` is one quiet line of small capitals over a figure or a section; `lines` cuts the text with an ellipsis;
    `emphasis` sets those exact phrases of a quiet sentence in ink.
  - metric {label?, value, unit?, delta? {value, direction? up|down|flat, good?}, caption?}: a headline figure, such as
    72,000 or 20–25%, never a sentence. Several metrics sit in a grid at one size. A currency sign is the `unit` and is
    set before the figure. A bare degree sign belongs in `value` (4°).
  - gauge {value, min?, max?, valueText?, label?, ends? [start, end], style? ring|arc, tone?}: one value on a scale, with
    its figure in the middle: a share done, a temperature between today's low and high, a score. min is 0 and max 100
    unless you set them; valueText is at most 16 characters.
  - progress {label?, value, max?, valueText?, tone?, steps? 2..12 (never >12; omit steps for >12 items) | segments? [{label, value, valueText?, tone?}] (2..6)}:
    one bar. `steps` cuts it into equal pieces for things you count, such as checks or lessons. `segments` in place of
    `value` shares one bar out with a key, such as storage or budget; what is left of `max` stays empty.
  - kv {items: [{label, value, mono?, tone?, badge?}]} (1..24): short settled facts. A value that is a sentence goes under
    its label; text says it better.
  - table {columns (1..6), rows (0..24), align? [left|center|right] one per column}: every row holds exactly as many
    cells as there are columns; pass null for an empty one. badge {label, status?, tone?}.
  - list {marker? dot|bar|number, items: [{title, subtitle?, lead?, icon?, status?, people?, tone?, meta?, at?, badge?, when?,
    action?}] (1..24)}: things of one kind, such as commits, meetings, to-dos or a queue. A row leads with its icon, else
    its status, else the face of its one person, else a dot in its tone; status and faces that do not lead end it. A day or an itinerary is `marker: "bar"` with each time in `lead` (at most 16 characters). Steps to
    follow are `marker: "number"`, one step a title; do not type the numbers yourself. `at` is an ISO time shown as how
    long ago, `meta` is any other short end text. An item's `when` picks which rows a size shows.
  - people is a list of up to 12 names, such as ["Lin", "Mei"]: who wrote, owns or joins it. Each name is drawn as a
    face in its own colour, so do not write the names again in the text.
  - icon is one of sun, moon, cloud, partly-cloudy, rain, snow, clock, calendar, location, bell, check, info, tag,
    train, airplane, car, shopping-bag; or a service, drawn as its own logo: github, linear, slack, notion, figma,
    stripe, google, gmail, google-calendar, google-drive, google-meet, zoom, microsoft-teams, outlook, telegram, wechat,
    feishu, dropbox, hubspot, monoid. Name the service a thing comes from.
  - chart {chart bar|line|dots (use "bar", never "bars"), labels (1..64), values | series (1..4 {name, values, tone?}), title?, unit?, tone?,
    highlight?, max?, from?}: a line is a smooth curve with its latest point marked; bars are pills with the peak solid;
    dots are a day or an item each, filled by its value (0 is empty), for a streak or attendance. `highlight` names the
    label that matters now. `max` shows how full each bar or dot is. `from` gives each bar's start, for ranges such as
    lows to highs. In a tile, and with dots, highlight, max or from, the chart is a small drawing without a grid.
  - diff {title?, segments: [{kind same|add|del, text}]}: a draft against its revision.
  - range_bar {label?, min, max, ranges: [{label?, start, end, tone?}] (1..8),
    ticks?: [string] (<=13, <=24 chars)}: one row per range on a shared scale, such as working
    hours across time zones.
  - svg {viewBox "minX minY w h", ariaLabel?, shapes (1..64)}: a small diagram. Shapes:
    path {d}, circle {cx, cy, r}, line {x1, y1, x2, y2}, rect {x, y, width, height, rx?},
    polyline|polygon {points}, text {x, y, text, anchor? start|middle|end, size?}; each with tone? (any tone, or muted),
    fill?, dash?, strokeWidth?, opacity?. A filled shape under words is drawn as a light wash. No colours, URLs, styles
    or scripts.
  - Controls bind a state key: stepper {bind, label, min, max, step?, unit?} for a small
    count, slider {bind, label, min, max, step?, unit?} for a wide range,
    segmented {bind, options: [{value, label}] (2..6), label?} to switch what `when` shows or to
    take an answer (start its key at "" and nothing is chosen yet),
    toggle {bind, label, note?, style? switch|check}, tabs {bind?, active?, items:
    [{id, label, body: [node]}] (1..8)} where `bind` and `active` hold an item's id, collapse {title, subtitle?, open?,
    bind?, body: [node]}.
  - button {label, variant? primary|secondary|ghost, action: single object
    {set|toggle|inc {by, min, max}|request|openUrl|expand|refresh}}: one primary button at most.
    link {label, href, detail?}. A list item takes the same action.
    `request` drafts its text into the chat for the person to send; `{key}` puts one value in it and `{$state}` every
    state key as a `key: value` line, so an answered form of several values reaches you in full. One decision is a
    `question` block beside the view, not a `segmented` and a button. `expand: true` opens a Home widget as a
    full workspace; it shows only in small, medium, and large (legacy `regular` aliases `small`). `refresh: true` triggers a silent in-place refresh on a Home widget.

  ### Draw it

  Say with a drawing what a drawing says faster than words. Find the one thing the person looks for, make it the only
  large figure, and put one small drawing or one sub-card beside it. Choose the drawing by what the numbers mean:
  - how it changes over time: a line, with `highlight` at now;
  - amounts per day or per item: bars; a range each: bars with `from`; how full each is: bars with `max`;
  - done or not, day by day: dots;
  - one value within its limits: a gauge; how far along: progress, with `steps` when they are counted;
  - parts of one whole: progress with `segments`;
  - two or three things compared: metrics in a grid, in insets when each is a thing of its own;
  - what happens when: a list with `marker: "bar"`; what to do in order: a list with `marker: "number"`.
  Put who, where from and how it stands in marks, not words: `people`, a service `icon`, `status`. Leave a drawing
  without a `tone`: it is drawn in ink, and on Home in the colour of the Space it stands in. Name success, warning or
  error only where the colour is the message, such as a check that failed or a stock that runs short; never for the
  subject, and never info on a drawing. Status glyphs and logos bring their own colour.
  Do not say the same number twice, in words and in a drawing. Do not invent values to fill a drawing: without a series
  there is no chart. These are ways to draw, not layouts to copy: two different results do not look alike.

  ## Home widgets

  A result the person keeps looking at (a Loop's latest run, a Schedule's day, a custom Home widget) is pinned to Home
  as a tile. Give it one view that suits every place it can be drawn. `$size` in a `when` is that place (`regular` is
  kept as a compatibility alias for `small`):
  - small (1x1, legacy alias `regular`), one square cell, 122 by 100 points under its head: one core focus—one metric
    or progress/gauge, or one figure and one small drawing/row. Two parts at most. No controls, no inset, no paragraph.
  - medium (2x1), one wide cell: a core summary—two to three metrics in a grid, or a headline metric beside a trend
    chart or compact list. Two parts at most.
  - large (2x2), the full tile, 288 wide and up to 266 tall under its head: overview + focus + one or two lists (e.g.,
    the figure beside its drawing in a grid of two, then insets or a list of up to three rows). Three parts at most. A
    short widget stays one cell high.
  - expanded, the opened workspace, and chat, a message: everything, with the controls and the whole list. A message
    shows what expanded shows unless a condition names chat.
  What does not fit a tile is dropped whole, from the last part, so choose what each size shows; do not shrink one
  layout. In large a figure with its caption takes 62 points, a small chart 76, an inset with a figure 68, a row 32, a
  shared bar 36, a button 32, and 12 stand between parts.
  `$size=large|expanded` holds at any size it names and `$size!=small` (or legacy `$size!=regular`) at any other;
  when no explicit `medium` condition or branch is authored, `medium` follows `small`/`regular` compatibility semantics.
  Without a condition a node shows everywhere. In a tile the title is one quiet line of small capitals and `small` shows
  only it and the icon: keep it to two or three words, and give a metric a `label` only when the title does not already
  name it. When a widget tracks a specific app, product, or service (such as GitHub, Linear, an iOS app, or a website),
  include a 16–20px rounded app logo or brand icon to the left of the title (`[logo] TITLE`, matching Meetings) — prefer
  a built-in brand `icon`, or use a real public `https://` icon URL returned by tools (e.g. App Store `artworkUrl60` or
  official icon, never invent a URL); alternatively place the brand mark in the bottom source line. Never place icons or
  key badges in the top-right 36×36 area, which is reserved for the system hover `...` menu. Add an `expand`
  button or item when the opened view holds more.

  Start from what the thing is, not from a table of its fields:
  - A monitored stream (releases, commits, alerts): small how many are new over bars by day; medium count beside trend
    bars; large the newest one beside those bars, then an inset with the last rows and their `at`.
  - Checks, builds, a release: small a ring of how many passed, or the count over `steps`; medium status metrics beside
    the progress bar; large the bar with what is left in words, then an inset with what is running or failed.
  - Weather or readings: small a gauge between the day's ends; medium current figure beside key readings; large the
    figure beside the hours ahead, then insets.
  - A business figure: small the figure over its line; medium two to three key figures or figure beside trend; large the
    figure with its change beside the line, then its parts as `segments`.
  - A schedule: small the next time and one row; medium next event and remaining count; large the day as a list with bars.
  - A habit or a checklist: small the count over dots; medium progress and streak beside dots; large two figures over
    dots, and the button that marks today.
  - A form, review or blind test: small an arc of how many are done; medium completion summary and status; large where
    it stands and an `expand` button; expanded the question, segmented choices bound to state, and one primary button
    whose `request` carries `{$state}`.
  A kv or a plain list of sentences is not the layout of a tile.
  """

  # Generalized <=110-word visual grammar manual used when Intelligent UI (CIR v1)
  # is enabled, replacing the 9.2 KB legacy view manual without app-specific rules.
  @intelligent_ui_manual """

  ## Intelligent UI (`code` -> CIR v1)

  Author restricted JSX (`useData`, `useState`, `useClock`) with native L1 components (`Surface`, `Stack`, `Row`, `Grid`, `Inset`, `Metric`, `List`, `Item`, `Chart`, `Gauge`, `Progress`, `Table`, `Tabs`, `Match`, `Media`, `LinkCard`, `Diff`, `Svg`, controls).
  Follow Apple HIG craft: quiet metadata, semantic `tone` (`neutral`/`brand`/`info`/`success`/`warning`/`error`) only when color conveys meaning, and `<Surface>`/`<List>`/`<Item>` with `people` (`string` or `{name, src?}`), `status`, and `icon`.
  Adapt Home tiles via `<Match small={...} medium={...} large={...} default={...}>`: `small` shows one focus (1 metric/progress/gauge), `medium` core summary (2–3 metrics or metric+trend), `large` overview+focus+1–2 lists (Loops refresh via `home.widget.refresh`).
  A decision goes in a `question` block, not a Button.
  Trust `<Tabs>` elastic layout and automatic overflow pagination—never hand-paginate.
  """

  defp views_manual(true), do: @views_manual
  defp views_manual(false), do: Level4.views_manual()

  @doc false
  def intelligent_ui_manual, do: String.trim(@intelligent_ui_manual)

  defp view_description(role, false), do: Level4.view_description(role)

  defp view_description("router", true),
    do:
      "Native declarative view tree. Root node with `type`: stack, row, grid, surface, inset, list, divider, text, metric, badge, progress, gauge, kv, table, chart, diff, range_bar, svg, tabs, collapse, toggle, slider, stepper, segmented, button, or link. Supports `when` conditions (key, !key, key=val, key!=val), `{expr}` interpolation over state keys, actions (set, toggle, inc, request, openUrl, expand, refresh), and `$size` conditions ($size=small, $size=medium, $size=large|expanded, $size!=small; legacy `regular` aliases `small`) that lay one view out for each Home widget size."

  defp view_description(_role, true),
    do:
      "The default for every new widget: a native declarative view tree (mutually exclusive with html/script). Root node with `type`: stack, row, grid, surface, inset, list, divider, text, metric, badge, progress, gauge, kv, table, chart, diff, range_bar, svg, tabs, collapse, toggle, slider, stepper, segmented, button, or link. Supports reactive `when` conditions (key, !key, key=val, key!=val), `{expr}` interpolation (arithmetic + - * / () round floor ceil abs min max over state keys), actions (set, toggle, inc, request, openUrl, expand, refresh), and `$size` conditions ($size=small, $size=medium, $size=large|expanded, $size!=small; legacy `regular` aliases `small`) that lay one view out for each Home widget size. Help lists each node's fields and the widget sizes."

  defp data_description(_home?),
    do:
      "Optional JSON data object (<= 64 KiB) bound to `useData(...)` when authoring restricted JSX `code`. Already fetched data; no secrets. Include source and observedAt ISO time for current facts."

  def router_manual(home? \\ false, intelligent_ui? \\ IntelligentUI.enabled?()) do
    pin_note =
      if home? do
        "\nPass `pin: {widget_id?, space_id?, space_name?, title?, icon?, size?, loop_id?, schedule_id?, owns_source?, base_view_rev?}` to create, fill, or replace a Home Widget in this single call (returns `widget_id`, `space_id`, `pinned: true` alongside `ui_ref` and `content`)."
      else
        ""
      end

    body = if intelligent_ui?, do: @intelligent_ui_manual, else: views_manual(home?)

    String.trim("""
    #{router_summary(intelligent_ui?)}
    #{body}
    Returns `{"ui_ref", "content"}`. Put the returned `content` block unchanged into `im_api.internal.send_message`'s `content` array alongside a brief conclusion (do not duplicate widget rows in text). After one validation repair failure, deliver plain text instead.#{pin_note}
    """)
  end

  def schema(home? \\ false, intelligent_ui? \\ IntelligentUI.enabled?()) do
    base_props = %{
      "view" => %{
        "type" => "object",
        "description" => view_description("worker", home?)
      },
      "state" => %{
        "type" => "object",
        "description" =>
          "Optional initial flat JSON object of scalar values (string, number, boolean, null; <= 128 keys, <= 32 KiB) for declarative `view` interactivity."
      },
      "summary" => %{
        "type" => "string",
        "description" => "Standalone plain-text answer, at most 4000 characters."
      },
      "previous_ui_ref" => %{
        "type" => ["string", "null"],
        "description" =>
          "Optional prior ui_ref for provenance. It grants no access. Use message reply IDs for the visible version chain."
      }
    }

    base_props =
      if intelligent_ui? do
        Map.merge(base_props, %{
          "code" => %{
            "type" => "string",
            "description" =>
              "Preferred: restricted L1 JSX source (<= 64 KiB) compiled to CIR v1 (`useData`, `useState`, `useClock`, L1 components). Mutually exclusive with `view`. For Home widgets, adapt all three tile sizes with `<Match small={...} medium={...} large={...} default={...}>`: `small` (1x1) single focus (<=2 metrics, <=4 list items, <=1 action; hard-enforced when pinned), `medium` (2x1) core summary of 2-3 metrics or metric+trend (advisory <=4 metrics, <=6 list items, <=2 actions), `large` (2x2) overview + focus + 1-2 lists (advisory <=6 metrics, <=12 list items, <=4 actions)."
          },
          "data" => %{
            "type" => "object",
            "description" => data_description(home?)
          }
        })
      else
        base_props
      end

    properties = if home?, do: Map.put(base_props, "pin", pin_schema()), else: base_props

    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => if(intelligent_ui?, do: ["summary"], else: ["summary", "view"]),
      "properties" => properties
    }
  end

  def create(args, ctx) do
    home? = HomeSpaces.enabled?(ctx)
    intelligent_ui? = IntelligentUI.enabled?(ctx)
    # Freeze legacy html/script writes across both Router and Worker roles.
    opts = [declarative_only: true, home: home?, intelligent_ui: intelligent_ui?]
    pin_spec = if is_map(args), do: Map.get(args, "pin"), else: nil

    case validate(args, opts) do
      {:ok, payload} ->
        persist(payload, ctx, home?, pin_spec)

      {:error, field, reason, suggestion} ->
        Jason.encode!(%{
          "error" => "invalid_dynamic_ui",
          "field" => field,
          "reason" => reason,
          "suggestion" => suggestion
        })
    end
  end

  @doc """
  Checks the arguments and answers the payload to store. A view may use what came
  with Home Spaces only with `home: true`.
  """
  def validate(args, opts \\ [])

  def validate(args, opts) when is_map(args) and is_list(opts) do
    home? = Keyword.get(opts, :home, false)
    intelligent_ui? = Keyword.get(opts, :intelligent_ui, IntelligentUI.enabled?())

    cond do
      Map.has_key?(args, "code") and not is_nil(args["code"]) ->
        if intelligent_ui? do
          validate_cir_code(args, home?)
        else
          {:error, "code", "Intelligent UI (CIR v1) is not enabled for this workspace",
           "Pass a declarative `view` and `summary` instead"}
        end

      Keyword.get(opts, :declarative_only, false) ->
        has_legacy_keys = Enum.any?(~w(html script data), &Map.has_key?(args, &1))

        if has_legacy_keys or not is_map(args["view"]) or map_size(args["view"]) == 0 do
          if intelligent_ui? do
            {:error, "view",
             "ui.create requires restricted JSX `code` or a declarative view (`view`); legacy html/script is frozen",
             "Pass restricted JSX `code` (+ optional `data`) or a declarative `view` (+ optional `state`) and `summary`"}
          else
            {:error, "view",
             "ui.create requires a declarative view (`view`); legacy html/script is frozen",
             "Pass a declarative `view` (+ optional `state`) and `summary`"}
          end
        else
          validate_declarative(args, home?)
        end

      Map.has_key?(args, "view") and not is_nil(args["view"]) ->
        validate_declarative(args, home?)

      true ->
        validate_legacy(args)
    end
  end

  def validate(_args, opts) when is_list(opts) do
    if Keyword.get(opts, :declarative_only, false) do
      {:error, "view",
       "ui.create requires restricted JSX `code` or a declarative view (`view`); legacy html/script is frozen",
       "Pass restricted JSX `code` (+ optional `data`) or a declarative `view` (+ optional `state`) and `summary`"}
    else
      {:error, "payload", "An object is required", "Use the ui.create schema"}
    end
  end

  defp validate_cir_code(args, _home?) do
    has_legacy_markup =
      (is_binary(args["html"]) and String.trim(args["html"]) != "") or
        (is_binary(args["script"]) and String.trim(args["script"]) != "")

    cond do
      has_legacy_markup ->
        {:error, "code", "Provide restricted JSX `code` without legacy html/script",
         "Omit html and script when authoring restricted JSX `code`"}

      Map.has_key?(args, "view") and not is_nil(args["view"]) ->
        {:error, "code", "Provide either `code` or `view`, not both",
         "Omit `view` when authoring restricted JSX `code`"}

      not is_binary(args["summary"]) or String.trim(args["summary"] || "") == "" or
          String.length(args["summary"]) > 4000 ->
        {:error, "summary", "A summary of 1 to 4000 characters is required",
         "Supply a standalone answer"}

      not is_nil(args["previous_ui_ref"]) and
          (not is_binary(args["previous_ui_ref"]) or
             not Regex.match?(~r/^[A-Za-z0-9_-]{1,100}$/, args["previous_ui_ref"])) ->
        {:error, "previous_ui_ref", "Invalid UI reference",
         "Use the ui_ref returned by ui.create"}

      true ->
        compile_opts = [
          data: args["data"],
          summary: args["summary"],
          home_widget: is_map(args["pin"])
        ]

        with {:ok, cir} <- Compiler.compile(args["code"], compile_opts) do
          payload =
            if is_binary(args["previous_ui_ref"]),
              do: Map.put(cir, "previous_ui_ref", args["previous_ui_ref"]),
              else: cir

          if byte_size(Jason.encode!(payload)) > @limit do
            {:error, "payload", "The UI exceeds 256 KiB", "Reduce UI nodes, state, and data"}
          else
            {:ok, payload}
          end
        end
    end
  end

  defp validate_declarative(args, home?) do
    has_legacy_markup =
      (is_binary(args["html"]) and String.trim(args["html"]) != "") or
        (is_binary(args["script"]) and String.trim(args["script"]) != "")

    args = if home?, do: %{args | "view" => DynamicUIView.complete(args["view"])}, else: args

    payload =
      args
      |> Map.take(~w(view state summary previous_ui_ref))
      |> Map.reject(fn {key, value} -> key in ["state", "previous_ui_ref"] and is_nil(value) end)
      |> Map.put("version", @levels["features"]["viewTree"])

    cond do
      has_legacy_markup ->
        {:error, "view", "Provide either view or html/script, not both",
         "Omit html and script when authoring a declarative view"}

      present_data?(args["data"]) ->
        {:error, "data", "A view reads state, not data",
         "Put the view's initial values in state, as flat scalar keys its {expr} reads"}

      not is_binary(args["summary"]) or String.trim(args["summary"] || "") == "" or
          String.length(args["summary"]) > 4000 ->
        {:error, "summary", "A summary of 1 to 4000 characters is required",
         "Supply a standalone answer"}

      not is_nil(args["previous_ui_ref"]) and
          (not is_binary(args["previous_ui_ref"]) or
             not Regex.match?(~r/^[A-Za-z0-9_-]{1,100}$/, args["previous_ui_ref"])) ->
        {:error, "previous_ui_ref", "Invalid UI reference",
         "Use the ui_ref returned by ui.create"}

      byte_size(Jason.encode!(payload)) > @limit ->
        {:error, "payload", "The UI exceeds 256 KiB", "Reduce view nodes and state"}

      true ->
        validate_view(payload, home?)
    end
  end

  defp validate_view(%{"view" => view} = payload, true) do
    with :ok <- DynamicUIView.validate(view, payload["state"]) do
      normalized_view = DynamicUIView.normalize_icon_aliases(view)

      {:ok,
       payload
       |> Map.put("view", normalized_view)
       |> Map.put("version", view_level(normalized_view))}
    end
  end

  defp validate_view(%{"view" => view} = payload, false) do
    with {:ok, view} <- DynamicUIView.Level4.validate(view, payload["state"]),
         do: {:ok, Map.put(payload, "view", DynamicUIView.normalize_icon_aliases(view))}
  end

  # The lowest level that shows the tree in full, so a view with nothing new
  # still shows on the clients that already carry level 4.
  defp view_level(view) do
    feature = if DynamicUIView.level5?(view), do: "viewWidget", else: "viewTree"
    @levels["features"][feature]
  end

  defp present_data?(nil), do: false
  defp present_data?(data) when is_map(data), do: map_size(data) > 0
  defp present_data?(data) when is_list(data), do: data != []
  defp present_data?(_), do: true

  defp validate_legacy(args) do
    payload =
      args
      |> Map.take(~w(html script data summary previous_ui_ref))
      |> Map.reject(fn {key, value} -> key == "previous_ui_ref" and is_nil(value) end)
      |> Map.put("version", @legacy_level)

    cond do
      not is_binary(args["html"]) or String.trim(args["html"] || "") == "" ->
        {:error, "html", "HTML is required", "Supply a Comma HTML fragment"}

      not is_binary(args["script"]) or not is_map(args["data"]) ->
        {:error, "script", "script must be a string and data must be an object",
         "Use an empty script for a static card"}

      not is_binary(args["summary"]) or String.trim(args["summary"] || "") == "" or
          String.length(args["summary"]) > 4000 ->
        {:error, "summary", "A summary of 1 to 4000 characters is required",
         "Supply a standalone answer"}

      not is_nil(args["previous_ui_ref"]) and
          (not is_binary(args["previous_ui_ref"]) or
             not Regex.match?(~r/^[A-Za-z0-9_-]{1,100}$/, args["previous_ui_ref"])) ->
        {:error, "previous_ui_ref", "Invalid UI reference",
         "Use the ui_ref returned by ui.create"}

      byte_size(Jason.encode!(payload)) > @limit ->
        {:error, "payload", "The UI exceeds 256 KiB", "Reduce code and data"}

      Regex.match?(
        ~r/\b(fetch|XMLHttpRequest|WebSocket|WebTransport|importScripts|Worker|SharedWorker|BroadcastChannel|import)\s*\(/,
        args["script"]
      ) ->
        {:error, "script", "Network and new execution contexts are unavailable",
         "Fetch data with authorized tools first. Use comma.request for refreshes"}

      true ->
        with {:ok, tree} <- Floki.parse_fragment(args["html"]),
             :ok <- validate_charts(tree),
             :ok <- validate_sdk_targets(tree, args["script"]),
             :ok <- validate_card_calls(tree, args["script"], args["data"]),
             {:ok, _state} <- validate_nodes(tree, 0, {0, MapSet.new()}) do
          {:ok, Map.put(payload, "version", level(args["script"], args["data"]))}
        else
          {:error, :sdk_target, "text", id, :structure} ->
            {:error, "script", "comma.text cannot update table structure at #{id}",
             "Author the layout in html. Update a text element inside each item with comma.text, and filter items with comma.visible"}

          {:error, :sdk_target, call, id, :missing} ->
            {:error, "script", "comma.#{call} target #{id} is not in html",
             "Author the element with id=\"#{id}\" in html, or call comma.#{call} with an id that html has"}

          {:error, :sdk_target, call, id, tags} ->
            {:error, "script",
             "comma.#{call} target #{id} is not a #{Enum.join(tags, " or ")} element in html",
             "Author <#{hd(tags)} id=\"#{id}\"> in html for comma.#{call}"}

          {:error, :card_kind, kind} ->
            {:error, "script", "comma.card has no #{kind} template",
             "Use one of: #{Enum.join(@card_kinds, ", ")}"}

          {:error, :card_target, id} ->
            {:error, "script", "comma.card target #{id} is not in html",
             "Author an empty element with that id, such as <section id=\"#{id}\"></section>"}

          {:error, :card_data, id, kind, problem} ->
            {:error, "data", "comma.card #{id} (#{kind}) data: #{problem}",
             "Pass the #{kind} fields the manual lists. Numbers are JSON numbers without units. Leave out values you do not know"}

          {:error, reason} ->
            {:error, "html", reason,
             "Use controlled Comma elements, attributes and class tokens from the tool schema"}
        end
    end
  end

  # The element each SDK call needs, as the runtime requires it: the runtime
  # stops the whole widget for an update whose target is missing or of another
  # kind. Literal targets are checked here so the Worker repairs the html;
  # targets the script computes are checked only by the runtime.
  @sdk_targets %{
    "text" => :any,
    "visible" => :any,
    "value" => ~w(input select progress),
    "table" => ~w(table),
    "chart" => ~w(comma-chart)
  }
  @table_structure ~w(table thead tbody tr)

  defp validate_sdk_targets(tree, script) do
    tags =
      tree
      |> Floki.find("[id]")
      |> Map.new(fn {tag, attributes, _children} ->
        {attributes |> Map.new() |> Map.fetch!("id"), tag}
      end)

    Regex.scan(
      ~r/\bcomma\.(text|visible|value|table|chart)\s*\(\s*["']([^"']{0,64})["']\s*,/,
      script,
      capture: :all_but_first
    )
    |> Enum.find_value(:ok, fn [call, id] ->
      tag = tags[id]
      need = @sdk_targets[call]

      cond do
        is_nil(tag) -> {:error, :sdk_target, call, id, :missing}
        call == "text" and tag in @table_structure -> {:error, :sdk_target, call, id, :structure}
        need != :any and tag not in need -> {:error, :sdk_target, call, id, need}
        true -> nil
      end
    end)
  end

  # The kind and target checks are early authoring feedback; the runtime checks
  # every resolved target. Data passed as comma.data or a key path under it, the
  # form the manual teaches, is checked against the card contract here, so the
  # Worker repairs it before a reader sees the card. Data the script builds is
  # checked by the runtime when the card renders.
  defp validate_card_calls(tree, script, data) do
    ids = tree |> Floki.find("[id]") |> Floki.attribute("id") |> MapSet.new()

    script
    |> card_calls()
    |> Enum.find_value(:ok, fn [id, kind | source] ->
      cond do
        kind not in @card_kinds ->
          {:error, :card_kind, kind}

        not MapSet.member?(ids, id) ->
          {:error, :card_target, id}

        source in [[], [""]] ->
          nil

        problem = card_data_problem(kind, hd(source), data) ->
          {:error, :card_data, id, kind, problem}

        true ->
          nil
      end
    end)
  end

  # Each comma.card call with a literal target and kind: [id, kind] or, with
  # data passed as comma.data or a key path under it, [id, kind, source].
  defp card_calls(script) do
    Regex.scan(
      ~r/\bcomma\.card\s*\(\s*["']([^"']{0,64})["']\s*,\s*["']([^"']{0,40})["'](?:\s*,\s*(comma\.data(?:\.[A-Za-z_$][\w$]*)*)\s*(?=[,)]))?/,
      script,
      capture: :all_but_first
    )
  end

  # The lowest runtime level that shows the widget, from the levels the card
  # contract states (level.ts in the client contract). It is the version of the
  # block and of the payload. A client below it shows the summary, so an older
  # client never draws a widget in part. A card kind the script computes, or a
  # card or chart reached other than by a literal call, cannot be read here, so
  # that widget takes the highest legacy level.
  defp level(script, data) do
    kinds = script |> card_calls() |> Enum.map(&Enum.at(&1, 1))
    charts = Regex.scan(~r/\bcomma\.chart\s*\(/, script)

    # `comma` used other than as `comma.name` (an alias, brackets,
    # destructuring) hides which calls the script makes.
    if Regex.match?(~r/(?<![\w$.-])comma(?![\w$-])(?!\s*\.\s*[A-Za-z_$])/, script) or
         length(kinds) < length(Regex.scan(~r/\bcomma\s*\.\s*card\b/, script)) or
         length(charts) < length(Regex.scan(~r/\bcomma\s*\.\s*chart\b/, script)) do
      @legacy_level
    else
      features =
        [
          {charts != [] and chart_series?(script, data), "chartSeries"},
          {"place" in kinds and place_map?(script, data), "placeMap"}
        ]
        |> Enum.filter(&elem(&1, 0))
        |> Enum.map(&@levels["features"][elem(&1, 1)])

      Enum.max([@levels["base"]] ++ Enum.map(kinds, &@levels["kinds"][&1]) ++ features)
    end
  end

  # A chart's values can come from data or from the script, so a widget that
  # draws a chart and names `series` in either counts as using several series.
  defp chart_series?(script, data),
    do: Regex.match?(~r/\bseries\b/, script) or names?(data, "series")

  # Places with coordinates draw on a map, which an older runtime lists without.
  defp place_map?(script, data),
    do: Regex.match?(~r/\blat\b/, script) or names?(data, "lat")

  defp names?(map, key) when is_map(map),
    do: Map.has_key?(map, key) or Enum.any?(Map.values(map), &names?(&1, key))

  defp names?(list, key) when is_list(list), do: Enum.any?(list, &names?(&1, key))
  defp names?(_value, _key), do: false

  defp card_data_problem(kind, source, data) do
    case fetch_card_data(data, source |> String.split(".") |> Enum.drop(2)) do
      {:ok, value} when is_map(value) ->
        if byte_size(Jason.encode!(value)) > @card_data_limit,
          do: "#{source} is over 31 KiB of JSON; shorten or drop text, or show fewer items",
          else: card_contract_problem(kind, omit_unknown(value))

      {:ok, _value} ->
        "#{source} must be an object"

      :error ->
        "#{source} is missing"
    end
  end

  defp fetch_card_data(value, []), do: {:ok, value}

  defp fetch_card_data(value, [key | rest]) when is_map_key(value, key),
    do: fetch_card_data(value[key], rest)

  defp fetch_card_data(_value, _path), do: :error

  # Null and blank text mean an unknown value, as they do in the templates.
  defp omit_unknown(map) when is_map(map) do
    for {key, value} <- map, not unknown?(value), into: %{}, do: {key, omit_unknown(value)}
  end

  defp omit_unknown(list) when is_list(list), do: Enum.map(list, &omit_unknown/1)
  defp omit_unknown(value), do: value

  defp unknown?(nil), do: true
  defp unknown?(value) when is_binary(value), do: String.trim(value) == ""
  defp unknown?(_value), do: false

  defp card_contract_problem(kind, value) do
    root = @card_schemas[kind]
    value = value |> limit_card_lists(root.schema) |> limit_dependent_lists(kind)

    case ExJsonSchema.Validator.validate(root, value, error_formatter: false) do
      {:error, errors} ->
        errors
        |> Enum.flat_map(&describe_card_error(&1, root.schema, value))
        |> Enum.take(3)
        |> Enum.join("; ")

      :ok ->
        needs_problem(root.schema["needs"] || [], value) ||
          same_length_problem(root.schema["sameLength"] || [], value)
    end
  end

  # Validate the same prefix that the templates render. Keep the original
  # payload intact because authored scripts can also read the remaining data.
  defp limit_card_lists(value, %{"type" => "object", "properties" => properties})
       when is_map(value) do
    Map.new(value, fn {key, child} ->
      {key, limit_card_lists(child, properties[key])}
    end)
  end

  defp limit_card_lists(value, %{"type" => "array", "items" => items} = schema)
       when is_list(value) do
    kept = if is_integer(schema["limit"]), do: Enum.take(value, schema["limit"]), else: value
    Enum.map(kept, &limit_card_lists(&1, items))
  end

  defp limit_card_lists(value, _schema), do: value

  # These two limits depend on other retained data, not a fixed list maximum.
  defp limit_dependent_lists(%{"subjects" => subjects, "rows" => rows} = value, "comparison")
       when is_list(subjects) and is_list(rows) do
    rows =
      Enum.map(rows, fn
        %{"values" => cells} = row when is_list(cells) ->
          %{row | "values" => Enum.take(cells, length(subjects))}

        row ->
          row
      end)

    %{value | "rows" => rows}
  end

  defp limit_dependent_lists(%{"groups" => groups} = value, "checklist") when is_list(groups) do
    {kept, _budget} =
      Enum.reduce(groups, {[], 12}, fn
        _group, {kept, 0} ->
          {kept, 0}

        %{"items" => items} = group, {kept, budget} when is_list(items) ->
          items = Enum.take(items, budget)
          {[%{group | "items" => items} | kept], budget - length(items)}

        group, {kept, budget} ->
          {[group | kept], budget}
      end)

    %{value | "groups" => Enum.reverse(kept)}
  end

  defp limit_dependent_lists(value, _kind), do: value

  defp describe_card_error(
         %ExJsonSchema.Validator.Error{error: error, path: pointer},
         schema,
         value
       ) do
    segments = pointer |> String.trim_leading("#") |> String.split("/", trim: true)
    at = card_path(segments)

    case error do
      %ExJsonSchema.Validator.Error.Required{missing: missing} ->
        Enum.map(missing, &"#{card_path(segments ++ [&1])} is required")

      %ExJsonSchema.Validator.Error.Type{expected: expected} ->
        ["#{at} must be #{type_words(expected)}, got #{card_value(value, segments)}"]

      %ExJsonSchema.Validator.Error.Enum{} ->
        allowed = schema_at(schema, segments)["enum"] |> Enum.join(", ")
        ["#{at} must be one of #{allowed}, got #{card_value(value, segments)}"]

      %ExJsonSchema.Validator.Error.Pattern{} ->
        case schema_at(schema, segments)["title"] do
          "url" ->
            ["#{at} must be an HTTPS URL"]

          "untimed" ->
            [
              "#{at} must not be blank or hold a clock time or time zone. " <>
                "Pass the moment as an ISO time in observedAt, or in at for a feed item"
            ]

          _other ->
            ["#{at} must not be blank"]
        end

      %ExJsonSchema.Validator.Error.AnyOf{} ->
        types = schema_at(schema, segments)["anyOf"] |> Enum.map(& &1["type"])
        ["#{at} must be #{type_words(types)}, got #{card_value(value, segments)}"]

      %ExJsonSchema.Validator.Error.MinItems{expected: count} ->
        ["#{at} needs at least #{count} entries"]

      %ExJsonSchema.Validator.Error.Minimum{expected: bound} ->
        ["#{at} must be at least #{bound}"]

      %ExJsonSchema.Validator.Error.Maximum{expected: bound} ->
        ["#{at} must be at most #{bound}"]

      %ExJsonSchema.Validator.Error.Format{} ->
        ["#{at} must be an ISO time"]

      _other ->
        [{message, _pointer}] =
          ExJsonSchema.Validator.Error.StringFormatter.format([
            %ExJsonSchema.Validator.Error{error: error, path: pointer}
          ])

        ["#{at}: #{message}"]
    end
  end

  # "#/days/0/high" becomes days[0].high, as the manual writes fields.
  defp card_path([]), do: "data"

  defp card_path(segments) do
    Enum.reduce(segments, "", fn segment, path ->
      cond do
        segment =~ ~r/^\d+$/ -> "#{path}[#{segment}]"
        path == "" -> segment
        true -> "#{path}.#{segment}"
      end
    end)
  end

  defp card_value(value, segments) do
    segments
    |> Enum.reduce(value, fn
      segment, list when is_list(list) -> Enum.at(list, String.to_integer(segment))
      segment, map when is_map(map) -> map[segment]
    end)
    |> Jason.encode!()
    |> String.slice(0, 60)
  end

  defp schema_at(schema, segments) do
    Enum.reduce(segments, schema, fn segment, current ->
      if segment =~ ~r/^\d+$/, do: current["items"], else: current["properties"][segment]
    end)
  end

  defp type_words(types) do
    types
    |> List.wrap()
    |> Enum.map(fn
      "number" -> "a number"
      "integer" -> "a whole number"
      "string" -> "text"
      "boolean" -> "true or false"
      "object" -> "an object"
      "array" -> "a list"
      "null" -> "null"
    end)
    |> Enum.join(" or ")
  end

  defp needs_problem([], _value), do: nil

  defp needs_problem(fields, value) do
    unless Enum.any?(fields, &(value[&1] not in [nil, []])),
      do: "data needs #{alternatives(fields)}"
  end

  # Lists that must have as many entries; "[]" in a path means every entry.
  defp same_length_problem(rules, value) do
    Enum.find_value(rules, fn [lists, other] ->
      with [{_at, expected}] <- lists_at(value, other) do
        Enum.find_value(lists_at(value, lists), fn {at, list} ->
          if length(list) != length(expected),
            do:
              "#{at} needs #{length(expected)} entries, as many as #{other}, not #{length(list)}"
        end)
      else
        _absent -> nil
      end
    end)
  end

  defp lists_at(value, path) do
    path
    |> String.split(".")
    |> Enum.reduce([{"", value}], fn segment, found ->
      key = String.trim_trailing(segment, "[]")

      Enum.flat_map(found, fn {at, current} ->
        child = if is_map(current), do: current[key]
        at = if at == "", do: key, else: "#{at}.#{key}"

        cond do
          key == segment ->
            [{at, child}]

          is_list(child) ->
            child |> Enum.with_index() |> Enum.map(fn {item, i} -> {"#{at}[#{i}]", item} end)

          true ->
            []
        end
      end)
    end)
    |> Enum.filter(fn {_at, list} -> is_list(list) end)
  end

  defp alternatives([only]), do: only

  defp alternatives(fields) do
    {others, [last]} = Enum.split(fields, -1)
    "#{Enum.join(others, ", ")} or #{last}"
  end

  defp validate_charts(tree) do
    if length(Floki.find(tree, "comma-chart")) <= 8,
      do: :ok,
      else: {:error, "A UI supports at most eight charts"}
  end

  def manual(home? \\ false, intelligent_ui? \\ IntelligentUI.enabled?()) do
    guide_section =
      if intelligent_ui? do
        @intelligent_ui_manual
      else
        views_manual(home?)
      end

    opening(home?, intelligent_ui?) <>
      "\n" <>
      @presentation <>
      guide_section <>
      """

      ## Legacy HTML/Script (frozen)

      Legacy `html`, `script`, and `comma.card` writes are frozen and rejected by `ui.create`.
      Author native views instead (`code` restricted JSX when enabled, or declarative `view` + `state`).

      ## Facts and liveness

      Every number, price, availability, progress value and control comes from fetched data.
      A fact the data does not hold stays out of the widget, and the accompanying text names
      the gap. If all requested data is missing, the result is text instead of an empty card.
      A widget shows the supplied snapshot or ticks locally, as a timer does. Opening it
      performs no data request; polling and streaming are unavailable. A countdown does not
      deliver notifications: it accompanies a reminder that the scheduling tool confirmed.
      Reopening a widget restores UI state. It cannot rerun a business operation.
      """
  end

  @doc "The complete call that help shows for ui.create: a declarative view with its state."
  def example_params do
    %{
      "state" => %{"servings" => 7},
      "view" => %{
        "type" => "surface",
        "title" => "Bagel Recipe Scaler",
        "subtitle" => "Scaled from the 12-bagel base",
        "children" => [
          %{
            "type" => "stepper",
            "bind" => "servings",
            "label" => "Bagels",
            "min" => 1,
            "max" => 24
          },
          %{"type" => "divider"},
          %{
            "type" => "kv",
            "items" => [
              %{"label" => "Bread flour", "value" => "{round(servings * 62.5)} g"},
              %{"label" => "Warm water", "value" => "{round(servings * 35)} g"},
              %{"label" => "Salt", "value" => "{round(servings * 1.5)} g"}
            ]
          },
          %{
            "type" => "button",
            "label" => "Add to list",
            "variant" => "primary",
            "action" => %{"request" => "Add the ingredients for {servings} bagels to my list"}
          }
        ]
      },
      "summary" => "Bagels for 7: 438 g bread flour, 245 g warm water, 11 g salt."
    }
  end

  @tags ~w(section div p span h2 h3 strong small label button input select option ul li table thead tbody tr th td br progress comma-chart comma-icon img link script a)
  @attributes ~w(id title aria-label for type value min max step checked disabled selected hidden class name src href alt rel)

  defp validate_nodes(nodes, depth, state) do
    Enum.reduce_while(nodes, {:ok, state}, fn node, {:ok, {count, ids}} ->
      result =
        cond do
          count >= 500 or depth > 20 -> {:error, "The UI tree exceeds 500 nodes or depth 20"}
          is_binary(node) -> {:ok, {count + 1, ids}}
          true -> validate_element(node, depth, {count + 1, ids})
        end

      case result do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_element({tag, attributes, children}, depth, {count, ids}) when tag in @tags do
    attrs = Map.new(attributes)
    id = attrs["id"]

    cond do
      Enum.any?(attributes, fn {name, value} ->
        name not in @attributes or String.length(value) > 4000
      end) ->
        {:error, "Unsupported attribute on " <> tag}

      not valid_resources?(tag, attrs, children) ->
        {:error,
         "Use HTTPS img src, link rel=stylesheet href, empty script src, or a href without nested controls. No inline script"}

      Enum.any?(
        String.split(attrs["class"] || ""),
        &(not Regex.match?(~r/^[a-zA-Z_][a-zA-Z0-9_-]{0,63}$/, &1))
      ) ->
        {:error, "Unsupported class on " <> tag}

      attrs["type"] && attrs["type"] not in ~w(button text number range checkbox) ->
        {:error, "Unsupported input type"}

      id && (not Regex.match?(~r/^[a-zA-Z][a-zA-Z0-9_-]{0,63}$/, id) or MapSet.member?(ids, id)) ->
        {:error, "Invalid or duplicate element id"}

      tag == "comma-icon" and
          attrs["name"] not in ~w(clock check info sun moon cloud partly-cloudy rain snow train) ->
        {:error, "Unsupported icon name"}

      true ->
        validate_nodes(children, depth + 1, {count, if(id, do: MapSet.put(ids, id), else: ids)})
    end
  end

  defp validate_element({tag, _attributes, _children}, _depth, {count, _ids}) do
    {:error,
     "Unsupported element <#{tag}> at node #{count}. Use section/div for layout and span/p/small for text"}
  end

  defp validate_element(_, _, _), do: {:error, "Unsupported HTML node"}

  defp valid_resources?(tag, attrs, children) do
    permitted = %{
      "src" => ~w(img script),
      "href" => ~w(link a),
      "rel" => ~w(link),
      "alt" => ~w(img)
    }

    attributes_valid =
      Enum.all?(permitted, fn {key, tags} -> not Map.has_key?(attrs, key) or tag in tags end)

    case tag do
      "a" ->
        attributes_valid and https_resource?(attrs["href"]) and
          Floki.find(children, "a, button, input, select") == []

      "img" ->
        attributes_valid and https_resource?(attrs["src"]) and is_binary(attrs["alt"])

      "link" ->
        attributes_valid and https_resource?(attrs["href"]) and attrs["rel"] == "stylesheet"

      "script" ->
        attributes_valid and https_resource?(attrs["src"]) and Enum.all?(children, &(&1 == ""))

      _ ->
        attributes_valid
    end
  end

  defp https_resource?(value) when is_binary(value) do
    case URI.new(value) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil}}
      when is_binary(host) and host != "" ->
        true

      _ ->
        false
    end
  end

  defp https_resource?(_), do: false

  @pin_allowed_keys ~w(widget_id target_widget_id space_id space_name title icon size loop_id schedule_id owns_source base_view_rev expected_revision)

  defp persist(payload, ctx, home?, pin_spec) do
    origin =
      if is_map(pin_spec) do
        SalixStore.ActingPerson.origin!(ctx) || %{}
      else
        SalixStore.ActingPerson.origin(ctx) || %{}
      end

    task_id =
      if origin["conversation_kind"] == "agent_task", do: origin["conversation_id"], else: nil

    id = Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)
    path = "/.salix/ui/" <> id <> ".json"

    with {:ok, event} <-
           StorageAuthorization.prepare_write(ctx.agent_id, path, Jason.encode!(payload), ctx),
         ui_ref = event["ref"]["uuid"],
         {:ok, pin_outcome} <-
           persist_home_registration_and_pin(ctx, origin, ui_ref, payload, home?, pin_spec) do
      block = %{
        "type" => "dynamic_ui",
        "origin_task_id" => task_id,
        "version" => payload["version"],
        "ui_ref" => ui_ref,
        "path" => path,
        "file_name" => id <> ".json",
        "mime_type" => "application/json",
        "summary" => payload["summary"],
        "text" => payload["summary"]
      }

      title = extract_title(payload)

      block =
        case title do
          nil -> block
          t -> Map.put(block, "title", t)
        end

      if pin_outcome == :none do
        maybe_refresh_bound_home_widgets(ctx, origin, ui_ref, payload, title)
      end

      advisories =
        if match?({:pinned, _, _}, pin_outcome) and Compiler.cir_payload?(payload) do
          Compiler.tile_budget_advisories(payload, home_widget: true)
        else
          []
        end

      response =
        %{"ui_ref" => ui_ref, "content" => block}
        |> merge_pin_outcome(pin_outcome)
        |> maybe_put_advisories(advisories)

      {Jason.encode!(response), [event]}
    else
      {:error, reason} -> raise "create dynamic UI: #{inspect(reason)}"
    end
  end

  defp persist_home_registration_and_pin(ctx, _origin, ui_ref, payload, false, _pin_spec) do
    with :ok <- maybe_register_home_ui_view(ctx, ui_ref, payload, false),
         do: {:ok, :none}
  end

  defp persist_home_registration_and_pin(ctx, _origin, ui_ref, payload, true, nil) do
    with :ok <- maybe_register_home_ui_view(ctx, ui_ref, payload, true),
         do: {:ok, :none}
  end

  defp persist_home_registration_and_pin(ctx, _origin, ui_ref, payload, true, pin_spec) do
    group_id = Map.get(ctx, :group_id) || Map.get(ctx, "group_id")

    cond do
      not (SalixAgent.GuestPolicy.allowed_tool?(ctx, "home.widget.pin") and
             SalixAgent.HomeSpaces.allowed_tool?(ctx, "home.widget.pin") and
               SalixAgent.CollaborationPolicy.allowed_tool?(ctx, "home.widget.pin")) ->
        with :ok <- maybe_register_home_ui_view(ctx, ui_ref, payload, true),
             do: {:ok, {:pin_error, "forbidden"}}

      not is_binary(group_id) or group_id == "" ->
        {:ok, {:pin_error, "missing_workspace_scope"}}

      not is_map(pin_spec) ->
        with :ok <- maybe_register_home_ui_view(ctx, ui_ref, payload, true),
             do: {:ok, {:pin_error, "pin must be an object"}}

      not is_map(payload["view"]) and not Compiler.cir_payload?(payload) ->
        {:ok, {:pin_error, "pin requires a declarative view or CIR v1"}}

      true ->
        resolved_widget_id =
          SalixAgent.Tools.HomeWidgets.resolve_pin_target_widget_id(group_id, pin_spec, ctx)

        auth_result =
          with :ok <- SalixAgent.Tools.HomeWidgets.authorize_worker_source_refs(pin_spec, ctx) do
            cond do
              is_binary(resolved_widget_id) ->
                SalixAgent.Tools.HomeWidgets.authorize_widget_write_with_mode(
                  group_id,
                  resolved_widget_id,
                  ctx,
                  allow_sealed_content_only?:
                    SalixAgent.Tools.HomeWidgets.content_only_widget_mutation?(pin_spec)
                )

              SalixAgent.Tools.HomeWidgets.ambiguous_home_widget_refresh_pin?(pin_spec, ctx) ->
                {:error, :ambiguous_target_widget}

              true ->
                {:ok, nil, :full}
            end
          end

        case auth_result do
          {:error, reason} ->
            _ = maybe_register_home_ui_view(ctx, ui_ref, payload, true)
            {:ok, {:pin_error, format_pin_error(reason)}}

          {:ok, authorized_widget, :content_only} ->
            raw_patch =
              SalixAgent.Tools.HomeWidgets.build_content_only_update_patch(
                pin_spec,
                authorized_widget,
                workspace_id: group_id,
                ui_ref: ui_ref,
                ui_payload: payload,
                require_known_ui_ref: true
              )
              |> Map.merge(
                SalixAgent.Tools.HomeWidgets.content_provenance_attrs(ctx, resolved_widget_id)
              )

            with {:ok, patch} <-
                   SalixAgent.Tools.HomeWidgets.fence_authorized_revision(
                     raw_patch,
                     authorized_widget
                   ),
                 :ok <- maybe_register_home_ui_view(ctx, ui_ref, payload, true),
                 {:ok, widget} <-
                   SalixStore.HomeWidgets.update(group_id, resolved_widget_id, patch) do
              {:ok, {:pinned, widget, nil}}
            else
              {:error, {:conflict, latest}} when is_map(latest) ->
                _ = maybe_register_home_ui_view(ctx, ui_ref, payload, true)
                {:ok, {:pin_conflict, latest}}

              {:error, reason} ->
                _ = maybe_register_home_ui_view(ctx, ui_ref, payload, true)
                {:ok, {:pin_error, format_pin_error(reason)}}
            end

          {:ok, authorized_widget, :full} ->
            raw_pin_attrs =
              pin_spec
              |> Map.take(@pin_allowed_keys)
              |> Map.delete("target_widget_id")
              |> then(fn map ->
                if is_binary(resolved_widget_id),
                  do: Map.put(map, "widget_id", resolved_widget_id),
                  else: map
              end)
              |> Map.merge(
                SalixAgent.Tools.HomeWidgets.content_provenance_attrs(ctx, resolved_widget_id)
              )

            fenced_result =
              if is_binary(resolved_widget_id) do
                SalixAgent.Tools.HomeWidgets.fence_authorized_revision(
                  raw_pin_attrs,
                  authorized_widget
                )
              else
                {:ok, raw_pin_attrs}
              end

            case fenced_result do
              {:error, {:conflict, latest}} when is_map(latest) ->
                _ = maybe_register_home_ui_view(ctx, ui_ref, payload, true)
                {:ok, {:pin_conflict, latest}}

              {:ok, pin_attrs} ->
                case SalixStore.HomeWidgets.register_and_pin_view(
                       group_id,
                       ui_ref,
                       payload,
                       pin_attrs,
                       prevalidated: true
                     ) do
                  {:ok, widget, created_space} ->
                    {:ok, {:pinned, widget, created_space}}

                  {:error, {:conflict, latest}} when is_map(latest) ->
                    _ = maybe_register_home_ui_view(ctx, ui_ref, payload, true)
                    {:ok, {:pin_conflict, latest}}

                  {:error, reason} ->
                    # Single transaction rolled back: still register ui_ref so the caller
                    # keeps a valid ui_ref + content and never loses the generated card.
                    _ = maybe_register_home_ui_view(ctx, ui_ref, payload, true)
                    {:ok, {:pin_error, format_pin_error(reason)}}
                end
            end
        end
    end
  end

  defp merge_pin_outcome(response, :none), do: response

  defp merge_pin_outcome(response, {:pinned, widget, created_space}) do
    response
    |> Map.merge(%{
      "pinned" => true,
      "widget_id" => widget["id"],
      "space_id" => widget["space_id"],
      "widget" => Map.delete(widget, "ui_payload")
    })
    |> then(fn map ->
      if created_space, do: Map.put(map, "created_space", created_space), else: map
    end)
  end

  defp merge_pin_outcome(response, {:pin_conflict, latest}) do
    Map.merge(response, %{
      "pinned" => false,
      "pin_error" => "conflict",
      "latest" => Map.delete(latest, "ui_payload")
    })
  end

  defp merge_pin_outcome(response, {:pin_error, reason}) do
    Map.merge(response, %{"pinned" => false, "pin_error" => reason})
  end

  defp maybe_put_advisories(response, []), do: response
  defp maybe_put_advisories(response, advisories), do: Map.put(response, "advisories", advisories)

  defp format_pin_error({:invalid_field, field, message}), do: "#{field}: #{message}"
  defp format_pin_error(reason) when is_binary(reason), do: reason
  defp format_pin_error(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp format_pin_error(reason), do: inspect(reason)

  defp maybe_register_home_ui_view(_ctx, _ui_ref, _payload, false), do: :ok

  defp maybe_register_home_ui_view(ctx, ui_ref, payload, true) do
    group_id = Map.get(ctx, :group_id) || Map.get(ctx, "group_id")

    if is_binary(group_id) and group_id != "" and is_map(payload) and
         (is_map(payload["view"]) or Compiler.cir_payload?(payload)) do
      case SalixStore.HomeWidgets.register_ui_view(group_id, ui_ref, payload) do
        :ok ->
          :ok

        {:error, :repo_unavailable} ->
          :ok

        {:error, reason} ->
          Logger.error(
            "DynamicUI.persist failed to register home_ui_views for ui_ref=#{ui_ref}: #{inspect(reason)}"
          )

          {:error, {:register_home_ui_view_failed, reason}}
      end
    else
      :ok
    end
  end

  defp maybe_refresh_bound_home_widgets(ctx, origin, ui_ref, payload, title) do
    group_id = Map.get(ctx, :group_id) || Map.get(ctx, "group_id")

    loop_entries = extract_explicit_loop_provenance(origin, ctx)
    schedule_state = extract_explicit_schedule_provenance(origin, ctx)

    if is_binary(group_id) and group_id != "" do
      has_loop? = loop_entries != []

      cond do
        has_loop? and schedule_state != :none ->
          :ok

        schedule_state == :conflict ->
          :ok

        has_loop? ->
          case resolve_explicit_loop_refresh(loop_entries) do
            {:ok, loop_id, inc, expected_sources} ->
              _ =
                SalixStore.HomeWidgets.refresh_by_source(
                  group_id,
                  %{loop_id: loop_id, schedule_id: nil},
                  ui_ref,
                  payload,
                  title,
                  expected_loop_incarnation: inc,
                  expected_loop_sources: expected_sources
                )

            :skip ->
              :ok
          end

        match?({:ok, _}, schedule_state) ->
          {:ok, schedule_id} = schedule_state

          _ =
            SalixStore.HomeWidgets.refresh_by_source(
              group_id,
              %{loop_id: nil, schedule_id: schedule_id},
              ui_ref,
              payload,
              title
            )

        true ->
          Enum.each(resolve_active_task_loop_ids(group_id, ctx), fn loop_id ->
            _ =
              SalixStore.HomeWidgets.refresh_by_source(
                group_id,
                %{loop_id: loop_id, schedule_id: nil},
                ui_ref,
                payload,
                title,
                []
              )
          end)
      end
    end

    :ok
  rescue
    _ -> :ok
  end

  defp extract_explicit_loop_provenance(origin, ctx) do
    origin_loop? =
      is_map(origin) and
        (origin["provider"] == "loop" or not is_nil(present_source_id(origin["loop_id"])))

    origin_entry =
      if origin_loop? do
        [
          {
            present_source_id(origin["loop_id"]),
            extract_int(origin["incarnation"] || origin["loop_incarnation"]),
            present_source_id(origin["source_message_id"]) ||
              present_source_id(SalixStore.ActingPerson.source_message_id(ctx))
          }
        ]
      else
        []
      end

    ctx_loop_id = present_source_id(Map.get(ctx, :loop_id) || Map.get(ctx, "loop_id"))

    ctx_entry =
      if is_binary(ctx_loop_id) do
        ctx_loop_source =
          if is_nil(origin) or origin_loop? do
            present_source_id(SalixStore.ActingPerson.source_message_id(ctx))
          else
            nil
          end

        [
          {
            ctx_loop_id,
            extract_int(
              Map.get(ctx, :loop_incarnation) || Map.get(ctx, "loop_incarnation") ||
                Map.get(ctx, :incarnation) || Map.get(ctx, "incarnation")
            ),
            ctx_loop_source
          }
        ]
      else
        []
      end

    raw_trusted = Map.get(ctx, :trusted_origins) || Map.get(ctx, "trusted_origins") || []

    trusted_origins =
      if is_map(raw_trusted), do: Map.values(raw_trusted), else: List.wrap(raw_trusted)

    trusted_entries =
      trusted_origins
      |> Enum.filter(fn o ->
        is_map(o) and (o["provider"] == "loop" or not is_nil(present_source_id(o["loop_id"])))
      end)
      |> Enum.map(fn o ->
        {
          present_source_id(o["loop_id"]),
          extract_int(o["incarnation"] || o["loop_incarnation"]),
          present_source_id(o["source_message_id"])
        }
      end)

    origin_entry ++ ctx_entry ++ trusted_entries
  end

  defp resolve_explicit_loop_refresh(entries) when is_list(entries) and entries != [] do
    all_loop_ids_present? = Enum.all?(entries, fn {lid, _inc, _src} -> is_binary(lid) end)
    unique_loop_ids = entries |> Enum.map(&elem(&1, 0)) |> Enum.uniq()
    all_incs_int? = Enum.all?(entries, fn {_lid, inc, _src} -> is_integer(inc) end)
    unique_incs = entries |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

    case {all_loop_ids_present?, unique_loop_ids, all_incs_int?, unique_incs} do
      {true, [loop_id], true, [inc]} ->
        sources =
          entries
          |> Enum.map(&elem(&1, 2))
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()

        {:ok, loop_id, inc, sources}

      _ ->
        :skip
    end
  end

  defp resolve_explicit_loop_refresh(_entries), do: :skip

  defp extract_int(val) when is_integer(val), do: val
  defp extract_int(_), do: nil

  defp resolve_active_task_loop_ids(group_id, ctx) when is_map(ctx) do
    task_conv_id =
      case ctx do
        %{agent_id: _} ->
          case SalixAgent.Loops.round_task(ctx) do
            {:ok, id} when is_binary(id) and id != "" -> id
            _ -> nil
          end

        _ ->
          nil
      end

    if is_binary(task_conv_id) do
      case SalixStore.Loops.list_active_ids_by_task_conversation(group_id, task_conv_id) do
        {:ok, ids} when is_list(ids) -> ids
        _ -> []
      end
    else
      []
    end
  end

  defp extract_explicit_schedule_provenance(origin, ctx) do
    origin_id = if is_map(origin), do: present_source_id(origin["schedule_id"]), else: nil

    ctx_id =
      present_source_id(Map.get(ctx, :schedule_id) || Map.get(ctx, "schedule_id"))

    raw_trusted = Map.get(ctx, :trusted_origins) || Map.get(ctx, "trusted_origins") || []

    trusted_origins =
      if is_map(raw_trusted), do: Map.values(raw_trusted), else: List.wrap(raw_trusted)

    trusted_ids =
      trusted_origins
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn o -> present_source_id(o["schedule_id"] || o[:schedule_id]) end)

    ids =
      ([origin_id, ctx_id] ++ trusted_ids)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case ids do
      [] -> :none
      [single] -> {:ok, single}
      [_ | _] -> :conflict
    end
  end

  defp present_source_id(val) when is_binary(val) do
    trimmed = String.trim(val)
    if trimmed == "", do: nil, else: trimmed
  end

  defp present_source_id(_), do: nil

  defp extract_title(payload) when is_map(payload) do
    cond do
      Compiler.cir_payload?(payload) ->
        Compiler.extract_title(payload)

      is_map(payload["view"]) ->
        DynamicUIView.extract_title(payload["view"])

      true ->
        script = payload["script"] || ""
        data = payload["data"] || %{}
        html = payload["html"] || ""

        card_title(script, data) ||
          normalize_title(data["title"]) ||
          html_title(html)
    end
  end

  defp extract_title(_payload), do: nil

  defp card_title(script, data) when is_binary(script) and is_map(data) do
    script
    |> card_calls()
    |> Enum.find_value(fn
      [_id, _kind, source] ->
        case fetch_card_data(data, source |> String.split(".") |> Enum.drop(2)) do
          {:ok, %{"title" => title}} -> normalize_title(title)
          _ -> nil
        end

      _ ->
        nil
    end)
  end

  defp card_title(_script, _data), do: nil

  defp html_title(html) when is_binary(html) do
    case Floki.parse_fragment(html) do
      {:ok, nodes} ->
        ~w(.widget-title h1 h2 h3)
        |> Enum.find_value(fn selector ->
          nodes
          |> Floki.find(selector)
          |> Enum.find_value(fn node -> node |> Floki.text() |> normalize_title() end)
        end)

      _ ->
        nil
    end
  end

  defp html_title(_html), do: nil

  defp normalize_title(value) when is_binary(value) do
    cleaned =
      value
      |> String.replace(~r/\s+/u, " ")
      |> String.trim()

    if cleaned == "" do
      nil
    else
      String.slice(cleaned, 0, 200)
    end
  end

  defp normalize_title(_value), do: nil
end
