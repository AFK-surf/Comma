defmodule SalixAgent.Tools.DynamicUI.Level4 do
  @moduledoc """
  What `ui.create` tells a model while Home Spaces is off for its Group
  (`SalixAgent.HomeSpaces`): the level 4 view tree that every released client
  draws. `SalixStore.DynamicUIView.Level4` takes the same tree. Both go when the
  flag does.
  """

  @doc "The first paragraph of the tool's description: the summary a Worker prompt shows."
  def intro(card_kinds) do
    """
    The default form of a structured, visual or interactive answer: native Comma UI. Compose a declarative `view` tree with optional `state`: layout (stack, row, grid, surface, divider), content (text, metric, badge, progress, kv, table, chart, diff, range_bar, svg, link), and controls (stepper, segmented, slider, toggle, tabs, collapse, button). The card templates (#{Enum.join(card_kinds, ", ")}) are frozen: they stay in legacy `html`/`script`/`data` widgets (comma.card), which still render; a view has no card node.
    """
  end

  def view_description("router"),
    do:
      "Native declarative view tree (Level 4). Root node with `type`: stack, row, grid, surface, divider, text, metric, badge, progress, kv, table, chart, diff, range_bar, svg, tabs, collapse, toggle, slider, stepper, segmented, button, or link. Supports `when` conditions (key, !key, key=val, key!=val), `{expr}` interpolation over state keys, and button actions (set, toggle, inc, request, openUrl)."

  def view_description(_role),
    do:
      "The default for every new widget: a native declarative view tree (Level 4, mutually exclusive with html/script). Root node with `type`: stack, row, grid, surface, divider, text, metric, badge, progress, kv, table, chart, diff, range_bar, svg, tabs, collapse, toggle, slider, stepper, segmented, button, or link. Supports reactive `when` conditions (key, !key, key=val, key!=val), `{expr}` interpolation (arithmetic + - * / () round floor ceil abs min max over state keys), and button actions (set, toggle, inc, request, openUrl). Help lists each node's fields."

  def data_description,
    do:
      "Already fetched data. No secrets. Include the source and the observation time, as an ISO time, for current facts."

  @views_manual """

  ## Views

  A `view` tree is the default for every new widget. Comma draws each node natively, with its
  own type, spacing and colour: quiet neutrals, figures in ink, one accent at most. Compose a
  few nodes; do not restyle them. State keys hold scalars; `{expr}` reads them in any text.
  Pass `view` and `summary` directly as `params` (never wrap in `{tool, params}`). A view takes no `data`. Every gap is a word: xs, sm, md or lg, never a number.
  - surface {title?, subtitle?, meta?, badge?, tone?, source?, observedAt?, children}: the one frame.
    source is plain text (<= 120 chars), not an object. observedAt is an ISO time with a zone,
    such as 2026-01-31T09:00:00Z. Do not nest surfaces.
  - stack {gap?, align? start|center|end|stretch, children}, row {gap?, align? start|center|end,
    justify? start|between|end, wrap?, children}, grid {cols 1..4, gap?, children}, divider.
  - text {text, role? title|heading|body|caption|mono, tone?, muted?, bold?}.
  - metric {label, value, unit?, delta? {value, direction?, good?}, caption?}: a headline
    figure. value is one short figure, words go in caption. Several metrics sit in a grid.
  - kv {items: [{label, value, mono?, tone?, badge?}]} (1..24) for short values (a
    sentence is a text node), table {columns (1..6),
    rows (0..24, each row matching columns length), align? [left|center|right] matching columns
    length}, badge {label, tone?}, progress {label?, value, max?, valueText?, tone?}.
  - chart {chart bar|line (use "bar", never "bars"), labels (1..64), values | series (1..4 {name, values, tone?}),
    title?, unit?}: a line is a smooth ink curve with its latest point marked; bars are
    pills with the peak solid. Values close together start from a floor under them.
  - diff {title?, segments: [{kind same|add|del, text}]}: a draft against its revision.
  - range_bar {label?, min, max, ranges: [{label?, start, end, tone?}] (1..8),
    ticks?: [string] (<=13, <=24 chars)}: one row per range on a shared scale, such as working
    hours across time zones.
  - svg {viewBox "minX minY w h", ariaLabel?, shapes (1..64)}: a small diagram. Shapes:
    path {d}, circle {cx, cy, r}, line {x1, y1, x2, y2}, rect {x, y, width, height, rx?},
    polyline|polygon {points}, text {x, y, text, anchor?, size?}; each with tone? (neutral,
    muted, brand, success, warning, error), fill? and dash? (true|false), strokeWidth?,
    opacity?. fill paints the shape solid: leave a shape behind text unfilled. No colours, URLs,
    styles or scripts.
  - Controls bind a state key: stepper {bind, label, min, max, step?, unit?} for a small
    count, slider {bind, label, min, max, step?, unit?} for a wide range,
    segmented {bind, options: [{value, label}] (2..6), label?} to switch what `when` shows,
    toggle {bind, label, note?, style? switch|check}, tabs {id, bind?, active?, items:
    [{id, label, body: [node]}]}, collapse {title, subtitle?, open?, bind?, body: [node]}.
  - button {label, variant? primary|secondary|ghost, action: single object
    {set|toggle|inc {by, min, max}|request|openUrl}}: one primary button at most. `request` only drafts
    text for the person to send; one decision is a `question` block beside the view.
    link {label, href, detail?}.
  """

  def views_manual, do: @views_manual
end
