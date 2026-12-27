defmodule SalixAgent.Tools.DynamicUI do
  @moduledoc "Agent-authored, immutable Conversation UI attachments."
  alias SalixAgent.HomeSpaces
  alias SalixAgent.StorageAuthorization
  alias SalixAgent.Tools.DynamicUI.Level4
  alias SalixStore.DynamicUIView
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
  @card_manual Enum.join(@card_contract["manual"], "\n")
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
  # The brand keys the client card host ships logos for.
  @card_brands ~w(apple apple-music app-store google google-play nvidia microsoft windows android linux bitcoin ethereum github linear notion slack figma jira atlassian vercel supabase framer webflow todoist npm stack-overflow product-hunt replit x reddit discord telegram wechat whatsapp tiktok instagram facebook linkedin threads bluesky pinterest snapchat medium substack youtube spotify twitch steam playstation xbox nintendo-switch chrome safari firefox duolingo openai anthropic claude gemini deepseek qwen kimi minimax mistral meta-ai grok perplexity midjourney microsoft-copilot cursor windsurf)

  # The first paragraph is the summary every Worker prompt shows, so it names
  # the card kinds: a Worker that never opens help still knows they exist.
  @intro """
  Show a structured or interactive result as native Comma UI. Compose a declarative `view` tree with optional `state`: layout (stack, row, grid, surface, inset, divider), content (text, metric, badge, progress, gauge, kv, list, table, chart, diff, range_bar, svg, link), and controls (stepper, segmented, slider, toggle, tabs, collapse, button). The card templates (#{Enum.join(@card_kinds, ", ")}) are frozen: they stay in legacy `html`/`script`/`data` widgets (comma.card), which still render; a view has no card node. The result of a Loop, a Schedule, or a custom Home widget is always one view laid out for each tile size with `$size`; help lists the layouts.
  """

  @details """

  Returns a content block for delivery through the Task result path.
  Widgets can present, compute, and filter data locally, but cannot fetch data or perform business actions.
  No credentials or private data in external resource URLs. Help lists each node type, card kind, and the SDK.
  """

  @presentation """
  ## Presentation

  Widgets suit structured results: forecasts, options to pick from, comparisons, metrics, trends, schedules, orders and deliveries, routes, and lists of places, items or updates. Simple answers and missing-data reports remain text. The original user's format choice governs.
  A list of the user's own to-dos is a checklist card, not Markdown checkboxes. An item can carry actions that propose adding it to the user's calendar, reminders or Routine, such as {label: "加到日历", prompt: "把「…」加到我的日历，11/5 16:00"}; the prompt names the item, its time and its source, so the Router can do it once the user sends it.
  The source and observation time stand in the visible widget as one short line (a card's source and observedAt fields; widget-meta or small in custom HTML) and in the fallback summary. In a widget of several cards, one card carries that line.
  Widget data gives observation times as ISO times; the widget shows them in the viewer's time zone.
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
  def description(home?), do: String.trim(opening(home?))

  defp opening(true), do: @intro <> @details
  defp opening(false), do: Level4.intro(@card_kinds) <> @details

  @doc "The disclosure candidate of `ui.create` as `role` reads it in this Group."
  def describe(%{"name" => "ui.create", "__source__" => :registry} = candidate, role, ctx) do
    home? = HomeSpaces.enabled?(ctx)

    texts =
      if role == "router" do
        %{
          "summary" => router_summary(),
          "manual" => router_manual(home?),
          "input_schema" => router_schema(home?)
        }
      else
        [summary | _] = String.split(description(home?), "\n\n", parts: 2)
        %{"summary" => summary, "manual" => manual(home?), "input_schema" => schema(home?)}
      end

    Map.merge(candidate, texts)
  end

  def describe(candidate, _role, _ctx), do: candidate

  def router_summary do
    "Show a structured or interactive result as native declarative Comma UI (`view` + optional `state` + `summary`)."
  end

  def router_schema(home? \\ false) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["view", "summary"],
      "properties" => %{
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
    }
  end

  @views_manual """

  ## Views

  A `view` tree is the default for every new widget. Comma draws each node natively, with its
  own type, spacing and colour: quiet neutrals, figures in ink, and colour where it says something. Compose a
  few nodes; do not restyle them. State keys hold scalars; `{expr}` reads them in any text.
  A view takes no `data`: write the values in the nodes or in `state`. Every gap is a word, xs, sm, md or lg, never a number.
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
  - progress {label?, value, max?, valueText?, tone?, steps? 2..12 | segments? [{label, value, valueText?, tone?}] (2..6)}:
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
    feishu, dropbox, hubspot. Name the service a thing comes from.
  - chart {chart bar|line|dots, labels (1..64), values | series (1..4 {name, values, tone?}), title?, unit?, tone?,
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
    {set|toggle|inc {by, min, max}|request|openUrl|expand}}: one primary button at most.
    link {label, href, detail?}. A list item takes the same action.
    `request` drafts its text into the chat for the person to send; `{key}` puts one value in it and `{$state}` every
    state key as a `key: value` line, so an answered form reaches you in full. `expand: true` opens a Home widget as a
    full workspace; it shows only in regular and large.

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
  as a tile. Give it one view that suits every place it can be drawn. `$size` in a `when` is that place:
  - regular, one square cell, 122 by 100 points under its head: one figure and one small drawing, or a gauge alone, or
    one figure and one row of a list. Two parts at most. No controls, no inset, no paragraph.
  - large, the full row, 288 wide and as tall as what it holds, from 100 to 266 under its head: the figure beside its
    drawing in a grid of two, then one more part: insets in a grid, an inset with a list of up to three rows, or a
    shared bar. Three parts at most. A short widget stays one cell high.
  - expanded, the opened workspace, and chat, a message: everything, with the controls and the whole list. A message
    shows what expanded shows unless a condition names chat.
  What does not fit a tile is dropped whole, from the last part, so choose what each size shows; do not shrink one
  layout. In large a figure with its caption takes 62 points, a small chart 76, an inset with a figure 68, a row 32, a
  shared bar 36, a button 32, and 12 stand between parts.
  `$size=large|expanded` holds at any size it names and `$size!=regular` at any other. Without a condition a node shows
  everywhere. In a tile the title is one quiet line of small capitals and `regular` shows only it and the icon: keep it
  to two or three words, and give a metric a `label` only when the title does not already name it. Add an `expand`
  button or item when the opened view holds more.

  Start from what the thing is, not from a table of its fields:
  - A monitored stream (releases, commits, alerts): regular how many are new over bars by day; large the newest one
    beside those bars, then an inset with the last rows and their `at`.
  - Checks, builds, a release: regular a ring of how many passed, or the count over `steps`; large the bar with what is
    left in words, then an inset with what is running or failed.
  - Weather or readings: regular a gauge between the day's ends; large the figure beside the hours ahead, then insets.
  - A business figure: regular the figure over its line; large the figure with its change beside the line, then its parts
    as `segments`.
  - A schedule: regular the next time and one row; large the day as a list with bars.
  - A habit or a checklist: regular the count over dots; large two figures over dots, and the button that marks today.
  - A form, review or blind test: regular an arc of how many are done; large where it stands and an `expand` button;
    expanded the question, segmented choices bound to state, and one primary button whose `request` carries `{$state}`.
  A kv or a plain list of sentences is not the layout of a tile.
  """

  defp views_manual(true), do: @views_manual
  defp views_manual(false), do: Level4.views_manual()

  defp view_description(role, false), do: Level4.view_description(role)

  defp view_description("router", true),
    do:
      "Native declarative view tree. Root node with `type`: stack, row, grid, surface, inset, list, divider, text, metric, badge, progress, gauge, kv, table, chart, diff, range_bar, svg, tabs, collapse, toggle, slider, stepper, segmented, button, or link. Supports `when` conditions (key, !key, key=val, key!=val), `{expr}` interpolation over state keys, actions (set, toggle, inc, request, openUrl, expand), and `$size` conditions ($size=regular, $size=large|expanded, $size!=regular) that lay one view out for each Home widget size."

  defp view_description(_role, true),
    do:
      "The default for every new widget: a native declarative view tree (mutually exclusive with html/script). Root node with `type`: stack, row, grid, surface, inset, list, divider, text, metric, badge, progress, gauge, kv, table, chart, diff, range_bar, svg, tabs, collapse, toggle, slider, stepper, segmented, button, or link. Supports reactive `when` conditions (key, !key, key=val, key!=val), `{expr}` interpolation (arithmetic + - * / () round floor ceil abs min max over state keys), actions (set, toggle, inc, request, openUrl, expand), and `$size` conditions ($size=regular, $size=large|expanded, $size!=regular) that lay one view out for each Home widget size. Help lists each node's fields and the widget sizes."

  defp data_description(false), do: Level4.data_description()

  defp data_description(true),
    do:
      "Only with html and script; a view takes none. Already fetched data. No secrets. Include the source and the observation time, as an ISO time, for current facts."

  def router_manual(home? \\ false) do
    String.trim("""
    #{router_summary()}
    #{views_manual(home?)}
    Returns `{"ui_ref", "content"}`. Put the returned `content` block unchanged into `im_api.internal.send_message`'s `content` array alongside a brief conclusion (do not duplicate widget rows in text). After one validation repair failure, deliver plain text instead.
    """)
  end

  def schema(home? \\ false) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["summary"],
      "properties" => %{
        "view" => %{
          "type" => "object",
          "description" => view_description("worker", home?)
        },
        "state" => %{
          "type" => "object",
          "description" =>
            "Optional initial flat JSON object of scalar values (string, number, boolean, null; <= 128 keys, <= 32 KiB) for declarative `view` interactivity."
        },
        "html" => %{
          "type" => "string",
          "description" =>
            "Legacy Comma HTML fragment (omit when using `view`). A card needs one empty element, such as <section id=\"card\"></section>. Elements: section, div, p, span, h2, h3, strong, small, label, button, input, select, option, ul, li, table, thead, tbody, tr, th, td, br, progress, comma-chart, comma-icon, img, link, script, a. Attributes: id, title, aria-label, for, type (button/text/number/range/checkbox), value, min, max, step, checked, disabled, selected, hidden, src (img/script, HTTPS), alt (img), href (link/a, HTTPS), rel (link, stylesheet). name (clock/check/info/sun/moon/cloud/partly-cloudy/rain/snow/train for comma-icon). class tokens: stack, row, grid, muted, metric, card, widget-grid, span-2, widget-head, widget-title, widget-meta, widget-body, widget-footer, hero, unit, sub, divider, list-item, grow, badge, primary, success, danger, icon-lg, icon-hero, tone-warm, tone-cool, feature, compact-grid, motion-enter, motion-stagger, spread, align-end, strip. External stylesheet class names are also allowed. HTTPS resource URLs only; no inline style or event handlers."
        },
        # A static widget passes an empty script, as the manual and the
        # correction below advise. The shared required-param check treats ""
        # as missing unless the string declares minLength 0.
        "script" => %{
          "type" => "string",
          "minLength" => 0,
          "description" =>
            "Worker JS SDK: comma.card(id,kind,data,variant?) renders a Comma card template from plain data into an empty element (kinds and fields in help); comma.data and comma.state are initial JSON; comma.on(id, event, fn) handles click/input/change with {value,checked}; comma.text(id,plainText) (never HTML or table containers), comma.value(id,value), comma.visible(id,bool), comma.save(json), comma.request(text), comma.every(milliseconds,fn), comma.chart(id,{labels,values,type}) or comma.chart(id,{labels,series:[{name,values}],type}) into a comma-chart element, comma.onState(fn). A chart has at most 64 labels, at most 4 series of finite values as long as the labels, and type bar or line. Date.now() is available. No DOM or connection APIs. Declare HTTPS dependencies with script src in html. All handlers must finish within one second."
        },
        "data" => %{
          "type" => "object",
          "description" => data_description(home?)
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
    }
  end

  def create(args, ctx) do
    opts = [declarative_only: router_role?(ctx), home: HomeSpaces.enabled?(ctx)]

    case validate(args, opts) do
      {:ok, payload} ->
        persist(payload, ctx)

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

    if Keyword.get(opts, :declarative_only, false) do
      has_legacy_keys = Enum.any?(~w(html script data), &Map.has_key?(args, &1))

      if has_legacy_keys or not is_map(args["view"]) or map_size(args["view"]) == 0 do
        {:error, "view",
         "Router ui.create requires a declarative view (html, script, and data are not allowed)",
         "Pass view, optional flat scalar state, and summary"}
      else
        validate_declarative(args, home?)
      end
    else
      if Map.has_key?(args, "view") and not is_nil(args["view"]) do
        validate_declarative(args, home?)
      else
        validate_legacy(args)
      end
    end
  end

  def validate(_args, opts) when is_list(opts) do
    if Keyword.get(opts, :declarative_only, false) do
      {:error, "view",
       "Router ui.create requires a declarative view (html, script, and data are not allowed)",
       "Pass view, optional flat scalar state, and summary"}
    else
      {:error, "payload", "An object is required", "Use the ui.create schema"}
    end
  end

  defp router_role?(ctx) when is_map(ctx), do: ctx[:role] == "router" or ctx["role"] == "router"
  defp router_role?(_ctx), do: false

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
    with :ok <- DynamicUIView.validate(view, payload["state"]),
         do: {:ok, Map.put(payload, "version", view_level(view))}
  end

  defp validate_view(%{"view" => view} = payload, false) do
    with {:ok, view} <- DynamicUIView.Level4.validate(view, payload["state"]),
         do: {:ok, Map.put(payload, "view", view)}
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

  def manual(home? \\ false) do
    opening(home?) <>
      "\n" <>
      @presentation <>
      views_manual(home?) <>
      """

      ## Cards (frozen)

      The card templates below are frozen for compatibility: no kind is added. Prefer a
      `view` tree for a new widget; a `view` tree has no `card` node. Use `comma.card`
      only in legacy `html`/`script`/`data` widgets when a frozen kind already fits the result.

      A card presents any result that fits a kind below. Comma renders it natively: layout,
      type, color, icons, theme and narrow widths come from the template, the same in every
      widget. A requested list or table describes the information; the card that fits shows it.
      The shape of the data names the kind: a few headline numbers are a metric, a number
      per date is a trend, a number per category is bars, parts of one total are a
      composition, and rows of several values are a table. A report is several such cards
      in one widget.
      The help example is a complete call. Its core:
        html: <section id="card"></section>
        script: comma.card('card', 'place', comma.data.place);
      Each card fills one empty element, and a widget can hold several cards. Comma picks a
      layout that the data can fill and keeps it stable for this widget. A variant is passed
      only when the user asks for that presentation; Comma ignores one the data cannot fill.
      Other SDK calls leave a card's element alone. To replace a card, call comma.card again
      with the same id. ui.create checks data passed as comma.data or comma.data.<key> against
      the fields below and names each mismatch. Repair it once. Data built in the script is
      checked only when the card renders.

      Fields hold display facts:
      - Each text field is one short fact in the reader's language, as its field describes:
        a status is a state such as "营业中", reviews is a count, meta is a few words of
        header context, title names the result.
      - A value that is unknown or unverified is left out, and the card shows the facts it
        has. Placeholder text such as "unknown", "N/A", "暂无" or "未核验" in a field reads as
        a fact. Gaps, caveats and verification notes belong in the accompanying text.
      - Numbers are JSON numbers without units, and show with the decimals they have.
        Moments are ISO times in the time fields. Text is plain text. Links are real HTTPS
        source or detail URLs.
      - A delta's value is text: the change with its unit and no sign, such as "37.6%" or
        "3 min". Its direction says which way the number went.
      - A list holds the entries that answer the question, up to its limit; entries past the
        limit are dropped. A count in the title matches the entries the card shows.
      - feed and options filter their own rows with filters and filterKeys. An item shows
        under the filters its filterKeys name, or under every filter when it has none. The
        first filter starts selected, so every keyed item lists its key. A list of 6 rows or
        fewer shows them all, without filters unless the user asks.
      - A running countdown sets endsAt to an absolute ISO deadline and counts down by itself,
        without comma.every. remainingSeconds is a static duration for a paused timer, with
        paused set to true. daysLeft is a static event-day display.
      - Checklist progress stays on this device, without comma.save.
      The html holds at most 500 nodes. The cards rendered into it bring a widget to at
      most 2,000 nodes: a card is 20 to 450 of them.

      #{@card_manual}
      brand draws a logo beside a card or an entry, and sourceBrand beside the source. Set
      it wherever the subject is one of the companies, products or services below, by its
      key. A stock takes its company's key: AAPL is apple. A name outside the list takes no
      brand and shows its initial:
      #{Enum.join(@card_brands, ", ")}.

      ## Custom HTML

      Custom HTML covers a result that no card kind fits. It is composed from the elements,
      attributes and class tokens in the input schema on the Comma theme; inline styles are
      unavailable.
      - One shell: <section class="card"> with widget-head (widget-title and an optional
        widget-meta), widget-body for the content, and widget-footer only for actions. A card
        element stands on its own, outside any shell. Content left outside a shell gets a
        shell of its own.
      - hero or metric marks the one main value; unit and sub add short context. list-item
        rows hold lists, badge holds short labels, success and danger mark status text that
        carries its own label. progress shows a share, as <progress value="62" max="100">.
        Icons: clock, check, info, sun, moon, cloud, partly-cloudy, rain, snow, train, each
        with an aria-label. Images have meaningful alt text, or empty alt when decorative.
      - An ISO time shows on the viewer's clock through the script, as
        comma.text('at', new Date(comma.data.observedAt).toLocaleString()).
      - Repeated items are authored in html with stable IDs. comma.text fills their leaf text
        as plain text and comma.visible filters them. comma.value updates existing controls.
        No dynamic HTML insertion is available.
      - Whole-item navigation wraps the item in a href with a real HTTPS source or detail URL,
        which opens in the App sidebar, and holds no other controls. A labeled button does
        local UI work or proposes a follow-up through comma.request; no button reports a
        business operation as done. Controls have keyboard focus, and a 44px hit area on
        touch screens.
      - Widgets have no entrance animations, expand/collapse controls or media playback.
      - A chart uses already fetched labels and values:
          html: <comma-chart id="trend" aria-label="Temperature trend"></comma-chart>
          script: comma.chart('trend',{labels:comma.data.labels,values:comma.data.values,type:'line'});
        Several series go as series: [{name, values}] in place of values, each as long as
        labels. A chart alone in a widget is a trend or bars card.

      ## Facts and liveness

      Every number, price, availability, progress value and control comes from fetched data.
      A fact the data does not hold stays out of the widget, and the accompanying text names
      the gap. If all requested data is missing, the result is text instead of an empty card.
      A widget shows the supplied snapshot or ticks locally, as a timer does. Opening it
      performs no data request; polling and streaming are unavailable. A countdown does not
      deliver notifications: it accompanies a reminder that the scheduling tool confirmed.
      Reopening a widget restores UI state. It cannot rerun a business operation.

      ## SDK budgets

      HTML, script and data together <= 256 KiB. One comma.card call's data <= 31 KiB.
      State <= 32 KiB.
      The html has <= 500 nodes and depth <= 20. The rendered widget has <= 2,000 nodes,
      <= 8 charts and <= 60 updates per second.
      The comma calls made in one run of the script, one handler or one tick are one update.
      comma.every intervals must be >= 1000 ms. comma.save replaces the local JSON state.
      comma.onState(fn) receives state changes from another open copy on this device.
      Render received state without calling comma.save again. Save only user changes.
      Keep IDs unique. External stylesheet classes are supported.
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

  defp persist(payload, ctx) do
    origin = SalixStore.ActingPerson.origin(ctx) || %{}

    task_id =
      if origin["conversation_kind"] == "agent_task", do: origin["conversation_id"], else: nil

    id = Base.url_encode64(SystemsRuntime.Proc.random_bytes(18), padding: false)
    path = "/.salix/ui/" <> id <> ".json"

    with {:ok, event} <-
           StorageAuthorization.prepare_write(ctx.agent_id, path, Jason.encode!(payload), ctx) do
      ui_ref = event["ref"]["uuid"]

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

      maybe_register_home_ui_view(ctx, ui_ref, payload)
      maybe_refresh_bound_home_widgets(ctx, origin, ui_ref, payload, title)

      {Jason.encode!(%{"ui_ref" => ui_ref, "content" => block}), [event]}
    else
      {:error, reason} -> raise "create dynamic UI: #{inspect(reason)}"
    end
  end

  defp maybe_register_home_ui_view(ctx, ui_ref, payload) do
    group_id = Map.get(ctx, :group_id) || Map.get(ctx, "group_id")

    if is_binary(group_id) and group_id != "" and is_map(payload) and is_map(payload["view"]) do
      _ = SalixStore.HomeWidgets.register_ui_view(group_id, ui_ref, payload)
    end

    :ok
  rescue
    _ -> :ok
  end

  defp maybe_refresh_bound_home_widgets(ctx, origin, ui_ref, payload, title) do
    group_id = Map.get(ctx, :group_id) || Map.get(ctx, "group_id")
    loop_id = origin["loop_id"] || Map.get(ctx, :loop_id) || Map.get(ctx, "loop_id")

    schedule_id =
      origin["schedule_id"] || Map.get(ctx, :schedule_id) || Map.get(ctx, "schedule_id")

    if is_binary(group_id) and group_id != "" and
         ((is_binary(loop_id) and loop_id != "") or
            (is_binary(schedule_id) and schedule_id != "")) do
      _ =
        SalixStore.HomeWidgets.refresh_by_source(
          group_id,
          %{loop_id: loop_id, schedule_id: schedule_id},
          ui_ref,
          payload,
          title
        )
    end

    :ok
  rescue
    _ -> :ok
  end

  defp extract_title(payload) when is_map(payload) do
    if is_map(payload["view"]) do
      DynamicUIView.extract_title(payload["view"])
    else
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
