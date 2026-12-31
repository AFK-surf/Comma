defmodule SalixStore.DynamicUIView do
  @moduledoc """
  Strict structural validator and title extractor for declarative Generative UI
  view trees (`payload.view`).

  `version: 4` is the base tree. A tree that uses what only a level 5 runtime
  shows (`level5?/1`) carries `version: 5`, so an older client shows its summary
  instead of a widget with parts missing.
  """

  # A tree a model writes may hold less than one a client draws or Slack converts.
  @limits %{authored: %{nodes: 250, depth: 12}, drawn: %{nodes: 500, depth: 20}}
  @max_state_keys 128
  @max_state_bytes 32 * 1024
  @max_text 4000
  @state_key_re ~r/^[a-zA-Z_][a-zA-Z0-9_.]{0,63}$/
  @tones ~w(neutral brand info success warning error)
  @gaps ~w(xs sm md lg)
  @aligns ~w(start center end stretch)
  @row_aligns ~w(start center end)
  @justifies ~w(start between end)
  @text_roles ~w(title heading body caption label mono)
  @variants ~w(primary secondary ghost)
  @directions ~w(up down flat)
  @diff_kinds ~w(same add del)
  # The places a widget is drawn in: a Home tile (`small` 1x1, `medium` 2x1, or
  # `large` 2x2; legacy `regular` aliases `small`), its opened workspace, or a
  # chat message. `$size` names the current one in `when`.
  @sizes ~w(small medium large expanded chat)
  @densities ~w(compact comfortable)
  # The glyphs every client draws (viewTree.ts `VIEW_ICONS`).
  @glyphs ~w(sun moon cloud partly-cloudy rain snow clock calendar location bell check info tag train airplane car shopping-bag git-pr git-merge git-commit git-branch circle-dot file-text users message-square check-circle alert-circle)
  # The services every client draws as their own logos (viewTree.ts `VIEW_BRANDS`).
  @brands ~w(github linear jira slack notion figma stripe google gmail google-calendar google-drive google-meet zoom microsoft-teams outlook telegram wechat feishu dropbox hubspot monoid)
  @icons @glyphs ++ @brands
  @statuses ~w(done active waiting failed todo)
  @max_people 12
  @max_list_items 24
  @markers ~w(dot bar number)
  @charts ~w(bar line dots)
  @gauges ~w(ring arc)
  @max_emphasis 8
  @svg_tones ~w(neutral muted brand info success warning error)
  @svg_anchors ~w(start middle end)
  @max_svg_shapes 64
  @svg_path_re ~r/^[MmLlHhVvCcSsQqTtAaZz0-9eE+\-.,\s]{1,2000}$/
  @svg_points_re ~r/^[0-9eE+\-.,\s]{1,2000}$/
  @view_box_re ~r/^\s*(-?\d+(?:\.\d+)?)\s+(-?\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s*$/

  @type error :: {:error, String.t(), String.t(), String.t()}

  alias SalixStore.IntelligentUI.Compiler

  @spec validate(term(), term(), :authored | :drawn) :: :ok | error()
  def validate(view, state, limits \\ :authored)

  def validate(%{"format" => "cir/1"}, _state, _limits) do
    {:error, "view",
     "CIR v1 payloads must be validated via SalixStore.IntelligentUI.Compiler.validate_cir/1, not as a legacy declarative view",
     "Pass CIR v1 payloads to SalixStore.IntelligentUI.Compiler.validate_cir/1 or use `code`"}
  end

  def validate(view, state, limits) when is_map(view) do
    with :ok <- validate_state(state),
         {:ok, _count} <- within(view, 0, 0, @limits[limits]),
         {:ok, _count} <- validate_node(view, {0, "view"}, 0) do
      :ok
    end
  end

  def validate(_view, _state, _limits) do
    {:error, "view", "view must be a JSON object with a type field",
     "Pass a declarative view node such as {\"type\":\"surface\",\"children\":[...]}"}
  end

  @doc """
  Authoritative UI payload/view version level:
  - `6` for CIR v1 (`format: "cir/1"`)
  - `5` for level 5 declarative view trees (`level5?/1`)
  - `4` for base declarative view trees
  """
  @spec level(map()) :: 4 | 5 | 6
  def level(%{"format" => "cir/1"}), do: Compiler.version()
  def level(%{"view" => %{} = view}), do: if(level5?(view), do: 5, else: 4)
  def level(%{} = view), do: if(level5?(view), do: 5, else: 4)

  @doc """
  Whether the tree uses something a level 4 runtime cannot show or would show
  only in part: a node, attribute, text role or tone that came with level 5,
  `$size` in a condition, the `expand` action, or `{$state}` in a request.
  Expects a tree `validate/3` accepted.
  """
  @spec level5?(map()) :: boolean()
  def level5?(%{} = node) do
    level5_node?(node) or size_condition?(node["when"]) or level5_action?(node["action"]) or
      info_tone?(node) or Enum.any?(child_nodes(node), &level5?/1)
  end

  defp level5_node?(%{"type" => type}) when type in ["inset", "list", "gauge"], do: true

  defp level5_node?(%{"type" => type, "status" => status})
       when type in ["surface", "badge"] and not is_nil(status),
       do: true

  defp level5_node?(%{"type" => "surface", "people" => people}) when not is_nil(people), do: true
  defp level5_node?(%{"type" => "text", "role" => "label"}), do: true
  defp level5_node?(%{"type" => "metric"} = node), do: is_nil(node["label"])

  defp level5_node?(%{"type" => "progress"} = node),
    do: not is_nil(node["steps"]) or not is_nil(node["segments"])

  defp level5_node?(%{"type" => "chart"} = node) do
    node["chart"] == "dots" or
      Enum.any?(["from", "max", "highlight", "tone"], &(not is_nil(node[&1])))
  end

  defp level5_node?(_), do: false

  # `info` came with level 5: in the node itself or in one of its parts.
  defp info_tone?(node) do
    parts =
      Enum.flat_map(~w(items ranges series shapes), &List.wrap(node[&1])) ++
        List.flatten(List.wrap(node["rows"]))

    Enum.any?([node | parts], &(is_map(&1) and &1["tone"] == "info"))
  end

  @doc """
  Normalizes legacy brand icon aliases (`stillfail`, `still.fail`, `still-fail`)
  to canonical `"monoid"` across a validated V5 view tree so persisted raw V5
  payloads always store the canonical brand name.
  """
  @spec normalize_icon_aliases(term()) :: term()
  def normalize_icon_aliases(%{} = node) do
    Map.new(node, fn
      {"icon", value} when is_binary(value) ->
        {"icon", canonicalize_icon_alias(value)}

      {key, value} ->
        {key, normalize_icon_aliases(value)}
    end)
  end

  def normalize_icon_aliases(nodes) when is_list(nodes),
    do: Enum.map(nodes, &normalize_icon_aliases/1)

  def normalize_icon_aliases(other), do: other

  defp canonicalize_icon_alias(value) when is_binary(value) do
    trimmed = String.trim(value)

    if String.starts_with?(trimmed, "https://") or String.starts_with?(trimmed, "http://") do
      value
    else
      normalized =
        trimmed
        |> String.downcase()
        |> String.replace(~r/[\s_]+/, "-")

      if normalized in ["stillfail", "still.fail", "still-fail"], do: "monoid", else: value
    end
  end

  @doc """
  The tree with what its author meant but left out, where only one reading is possible. Takes a
  tree `validate/3` has not seen yet and leaves whatever is malformed as it is.

  - A `tabs` node and a tab with no id get one.
  - The title of an `inset`, which has no such field, becomes a label at its top.
  - A chat message shows what `expanded` shows when no condition names `chat`. Without this a
    view laid out only for Home is an empty card in the conversation that delivers it.
  - Harmless presentation slips (unregistered string `icon` names, casing/whitespace on style
    enums, `{label}` badge objects where a plain string badge is expected, padded timestamps) are
    normalized so models do not burn a full rewrite round-trip on minor cosmetic typos.
  """
  @spec complete(term()) :: term()
  def complete(view) do
    view
    |> normalize_harmless()
    |> fill_tab_ids()
    |> label_insets()
    |> expanded_in_chat()
  end

  @normalizable_enum_keys ~w(tone gap align justify role variant direction density status marker style chart kind anchor)

  defp normalize_harmless(%{} = node) do
    node
    |> Map.new(fn {key, value} -> {key, normalize_harmless_field(key, value, node)} end)
    |> drop_unknown_string_icon()
  end

  defp normalize_harmless(nodes) when is_list(nodes), do: Enum.map(nodes, &normalize_harmless/1)
  defp normalize_harmless(other), do: other

  defp normalize_harmless_field("icon", value, _node) when is_binary(value) do
    trimmed = String.trim(value)

    if String.starts_with?(trimmed, "https://") or String.starts_with?(trimmed, "http://") do
      trimmed
    else
      normalized =
        trimmed
        |> String.downcase()
        |> String.replace(~r/[\s_]+/, "-")

      case normalized do
        s when s in ["stillfail", "still.fail", "still-fail"] -> "monoid"
        other -> other
      end
    end
  end

  defp normalize_harmless_field("badge", %{"label" => label}, _node) when is_binary(label),
    do: String.trim(label)

  defp normalize_harmless_field(key, value, _node)
       when key in @normalizable_enum_keys and is_binary(value) do
    value |> String.trim() |> String.downcase()
  end

  defp normalize_harmless_field(key, value, _node)
       when key in ["observedAt", "at"] and is_binary(value) do
    String.trim(value)
  end

  defp normalize_harmless_field(_key, value, _node), do: normalize_harmless(value)

  defp drop_unknown_string_icon(%{"icon" => icon} = node) when is_binary(icon) do
    if icon in @icons or valid_public_https_icon_url?(icon) do
      node
    else
      Map.delete(node, "icon")
    end
  end

  defp drop_unknown_string_icon(node), do: node

  defp label_insets(%{"type" => "inset", "title" => title, "children" => children} = node)
       when is_binary(title) and is_list(children) do
    label = if String.trim(title) == "", do: [], else: [label(title)]

    node |> Map.delete("title") |> Map.put("children", label ++ label_insets(children))
  end

  defp label_insets(%{} = node),
    do: Map.new(node, fn {key, value} -> {key, label_insets(value)} end)

  defp label_insets(nodes) when is_list(nodes), do: Enum.map(nodes, &label_insets/1)
  defp label_insets(other), do: other

  defp label(text), do: %{"type" => "text", "role" => "label", "text" => text}

  defp expanded_in_chat(%{} = node) do
    node = Map.new(node, fn {key, value} -> {key, expanded_in_chat(value)} end)

    case size_condition(node["when"]) do
      {operator, sizes} ->
        uniq_sizes = Enum.uniq(sizes)

        cond do
          # This node explicitly names `chat`: keep its own condition untouched
          # without suppressing completion on sibling or descendant nodes.
          "chat" in uniq_sizes ->
            node

          # `$size=regular`, `$size=large`, `$size=regular|large`, `$size!=regular`,
          # `$size!=large`, `$size!=regular|large` already evaluate identically in
          # `chat` and `expanded`.
          "expanded" not in uniq_sizes ->
            node

          # Legacy `$size=regular|large|expanded` or new `$size=small|medium|large|expanded`
          # covers all Home sizes (including expanded -> chat).
          Enum.all?(["small", "large", "expanded"], &(&1 in uniq_sizes)) and
              (length(uniq_sizes) == 3 or "medium" in uniq_sizes) ->
            if operator == :eq do
              Map.delete(node, "when")
            else
              %{node | "when" => "$size=chat"}
            end

          # `$size=expanded`, `$size=large|expanded`, `$size!=expanded`, etc.
          true ->
            %{node | "when" => node["when"] <> "|chat"}
        end

      nil ->
        node
    end
  end

  defp expanded_in_chat(nodes) when is_list(nodes), do: Enum.map(nodes, &expanded_in_chat/1)
  defp expanded_in_chat(other), do: other

  defp fill_tab_ids(view) do
    taken_tabs = collect_tabs_ids(view, MapSet.new())
    {completed, _state} = do_fill_tab_ids(view, {1, taken_tabs})
    completed
  end

  defp collect_tabs_ids(%{"type" => "tabs"} = node, acc) do
    acc =
      case node["id"] do
        id when is_binary(id) and id != "" -> MapSet.put(acc, id)
        _ -> acc
      end

    Enum.reduce(List.wrap(node["items"]), acc, fn
      %{"body" => body}, acc when is_list(body) ->
        Enum.reduce(body, acc, &collect_tabs_ids/2)

      _, acc ->
        acc
    end)
  end

  defp collect_tabs_ids(%{} = node, acc) do
    Enum.reduce(~w(children body), acc, fn key, acc ->
      case node do
        %{^key => nodes} when is_list(nodes) -> Enum.reduce(nodes, acc, &collect_tabs_ids/2)
        _ -> acc
      end
    end)
  end

  defp collect_tabs_ids(_, acc), do: acc

  defp do_fill_tab_ids(%{"type" => "tabs", "items" => [_ | _] = items} = node, {next_idx, taken}) do
    {node, state} =
      case node["id"] do
        id when not is_nil(id) ->
          {node, {next_idx, taken}}

        nil ->
          {tabs_id, next_idx, taken} = alloc_tabs_id(next_idx, taken)
          {Map.put(node, "id", tabs_id), {next_idx, taken}}
      end

    taken_items = for %{"id" => id} <- items, do: id

    {rev_items, final_state} =
      items
      |> Enum.with_index(1)
      |> Enum.reduce({[], state}, fn
        {%{} = item, n}, {acc, st} ->
          item = put_id(item, free_tab_id(n, taken_items))
          {filled_item, next_st} = do_fill_tab_ids(item, st)
          {[filled_item | acc], next_st}

        {item, _n}, {acc, st} ->
          {[item | acc], st}
      end)

    {Map.put(node, "items", Enum.reverse(rev_items)), final_state}
  end

  defp do_fill_tab_ids(%{} = node, state) do
    Enum.reduce(~w(children body), {node, state}, fn key, {acc_node, acc_state} ->
      case acc_node do
        %{^key => [_ | _] = nodes} ->
          {rev_nodes, next_state} =
            Enum.reduce(nodes, {[], acc_state}, fn child, {list_acc, st} ->
              {filled, next_st} = do_fill_tab_ids(child, st)
              {[filled | list_acc], next_st}
            end)

          {%{acc_node | key => Enum.reverse(rev_nodes)}, next_state}

        _ ->
          {acc_node, acc_state}
      end
    end)
  end

  defp do_fill_tab_ids(other, state), do: {other, state}

  defp alloc_tabs_id(n, taken) do
    candidate = "tabs_#{n}"

    if MapSet.member?(taken, candidate) do
      alloc_tabs_id(n + 1, taken)
    else
      {candidate, n + 1, MapSet.put(taken, candidate)}
    end
  end

  defp put_id(%{"id" => id} = node, _) when not is_nil(id), do: node
  defp put_id(node, id), do: Map.put(node, "id", id)

  defp free_tab_id(n, taken) do
    id = "tab#{n}"
    if id in taken, do: free_tab_id("#{n}a", taken), else: id
  end

  @doc """
  The nodes directly inside a node: its children, its body and its tabs' bodies.
  Leaves out what is not a node, for `validate/3` to answer.
  """
  @spec child_nodes(map()) :: [map()]
  def child_nodes(%{} = node) do
    tabs =
      if node["type"] == "tabs", do: Enum.filter(List.wrap(node["items"]), &is_map/1), else: []

    [node["children"], node["body"] | Enum.map(tabs, & &1["body"])]
    |> Enum.flat_map(&List.wrap/1)
    |> Enum.filter(&is_map/1)
  end

  @doc """
  Whether a `$size` condition holds at `size`, or `nil` for a condition on state.
  `$size=large|expanded` holds at any size it names and `$size!=regular` at any other.
  """
  @spec size_match(term(), String.t()) :: boolean() | nil
  def size_match(condition, size) do
    norm_size = normalize_view_size(size)

    case size_condition(condition) do
      {:eq, sizes} -> norm_size in sizes
      {:neq, sizes} -> norm_size not in sizes
      nil -> nil
    end
  end

  defp normalize_view_size("regular"), do: "small"
  defp normalize_view_size(size), do: size

  defp size_condition(condition) when is_binary(condition) do
    case Regex.run(~r/^\s*\$size\s*(!?=)(.*)$/s, condition) do
      [_, operator, sizes] ->
        {if(operator == "=", do: :eq, else: :neq),
         sizes |> String.split("|") |> Enum.map(&(String.trim(&1) |> normalize_view_size()))}

      _ ->
        nil
    end
  end

  defp size_condition(_), do: nil
  defp size_condition?(condition), do: size_condition(condition) != nil

  defp level5_action?(%{"expand" => _}), do: true
  defp level5_action?(%{"refresh" => _}), do: true

  defp level5_action?(%{"request" => request}) when is_binary(request),
    do: String.contains?(request, "{$state}")

  defp level5_action?(_), do: false

  @spec extract_title(term()) :: String.t() | nil
  def extract_title(%{"format" => "cir/1"} = cir), do: Compiler.extract_title(cir)

  def extract_title(%{"type" => "surface", "title" => title}) when is_binary(title) do
    normalize_title(title)
  end

  def extract_title(%{"type" => "text", "role" => role, "text" => text})
      when role in ["title", "heading"] and is_binary(text) do
    normalize_title(text)
  end

  def extract_title(%{"children" => children}) when is_list(children) do
    Enum.find_value(children, &extract_title/1)
  end

  def extract_title(%{"body" => body}) when is_list(body) do
    Enum.find_value(body, &extract_title/1)
  end

  def extract_title(%{"type" => "tabs", "items" => items}) when is_list(items) do
    Enum.find_value(items, fn
      %{"body" => body} when is_list(body) -> Enum.find_value(body, &extract_title/1)
      _ -> nil
    end)
  end

  def extract_title(_), do: nil

  defp normalize_title(value) when is_binary(value) do
    cleaned = value |> String.replace(~r/\s+/u, " ") |> String.trim()
    if cleaned == "", do: nil, else: String.slice(cleaned, 0, 200)
  end

  defp validate_state(nil), do: :ok

  defp validate_state(state) when is_map(state) do
    cond do
      map_size(state) > @max_state_keys ->
        {:error, "state", "state has more than #{@max_state_keys} keys",
         "Keep initial state compact with at most #{@max_state_keys} keys"}

      byte_size(Jason.encode!(state)) > @max_state_bytes ->
        {:error, "state", "state exceeds 32 KiB", "Reduce initial state size"}

      true ->
        Enum.find_value(state, :ok, fn {k, v} ->
          cond do
            not valid_state_key?(k) ->
              {:error, "state", "Invalid state key #{inspect(k)}",
               "Use camelCase or snake_case keys matching [a-zA-Z_][a-zA-Z0-9_.]{0,63}: a hyphen reads as minus in {expr}"}

            not valid_scalar?(v) ->
              {:error, "state", "state.#{k} must be a string, number, boolean, or null",
               "Store only scalar values in widget state"}

            true ->
              nil
          end
        end)
    end
  end

  defp validate_state(_),
    do: {:error, "state", "state must be an object", "Pass a flat JSON object of scalar values"}

  defp within(_node, depth, _count, %{depth: max}) when depth > max,
    do: {:error, "view", "The UI tree exceeds depth #{max}", "Flatten nested containers"}

  defp within(_node, _depth, count, %{nodes: max}) when count >= max,
    do: {:error, "view", "The UI tree exceeds #{max} nodes", "Reduce the number of nodes"}

  defp within(node, depth, count, limits) do
    Enum.reduce_while(child_nodes(node), {:ok, count + 1}, fn child, {:ok, count} ->
      case within(child, depth + 1, count, limits) do
        {:ok, count} -> {:cont, {:ok, count}}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_node(node, depth, count) when is_map(node) do
    with :ok <- validate_when(node["when"]) do
      validate_typed_node(node["type"], node, depth, count + 1)
    end
  end

  defp validate_node(_node, {_, path}, _count) do
    {:error, "view", "Each view node must be a JSON object (at #{path})",
     "Pass an object with a valid type"}
  end

  defp validate_children(children, loc, count, segment \\ "children", label \\ nil)

  defp validate_children(children, {depth, path}, count, segment, _) when is_list(children) do
    Enum.reduce_while(Enum.with_index(children), {:ok, count}, fn {child, i}, {:ok, acc} ->
      case validate_node(child, {depth + 1, "#{path}.#{segment}[#{i}]"}, acc) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_children(_children, _loc, _count, segment, label) do
    {:error, "view", "#{label || segment} must be a list of nodes",
     "Provide a JSON array of view nodes"}
  end

  defp validate_typed_node("stack", node, depth, count) do
    with :ok <- optional_enum(node["gap"], @gaps, "stack.gap"),
         :ok <- optional_enum(node["align"], @aligns, "stack.align") do
      validate_children(node["children"], depth, count)
    end
  end

  defp validate_typed_node("row", node, depth, count) do
    with :ok <- optional_enum(node["gap"], @gaps, "row.gap"),
         :ok <- optional_enum(node["align"], @row_aligns, "row.align"),
         :ok <- optional_enum(node["justify"], @justifies, "row.justify"),
         :ok <- optional_bool(node["wrap"], "row.wrap") do
      validate_children(node["children"], depth, count)
    end
  end

  defp validate_typed_node("grid", node, depth, count) do
    with :ok <- optional_int_range(node["cols"], 1, 4, "grid.cols"),
         :ok <- optional_enum(node["gap"], @gaps, "grid.gap") do
      validate_children(node["children"], depth, count)
    end
  end

  defp validate_typed_node("surface", node, depth, count) do
    with :ok <- optional_text(node["title"], "surface.title", 200),
         :ok <- optional_text(node["subtitle"], "surface.subtitle", 400),
         :ok <- optional_text(node["meta"], "surface.meta", 200),
         :ok <- optional_text(node["badge"], "surface.badge", 80),
         :ok <- optional_enum(node["tone"], @tones, "surface.tone"),
         :ok <- optional_enum(node["status"], @statuses, "surface.status"),
         :ok <- optional_people(node["people"], "surface.people"),
         :ok <- optional_icon(node["icon"], "surface.icon"),
         :ok <- optional_enum(node["density"], @densities, "surface.density"),
         :ok <- optional_text(node["source"], "surface.source", 120),
         :ok <- optional_iso_time(node["observedAt"], "surface.observedAt") do
      validate_children(node["children"], depth, count)
    end
  end

  defp validate_typed_node("inset", node, depth, count) do
    with :ok <- optional_enum(node["gap"], @gaps, "inset.gap") do
      validate_children(node["children"], depth, count, "children", "inset.children")
    end
  end

  defp validate_typed_node("list", node, _depth, count) do
    with :ok <- optional_enum(node["marker"], @markers, "list.marker") do
      validate_list_items(node["items"], count)
    end
  end

  defp validate_typed_node("divider", _node, _depth, count), do: {:ok, count}

  defp validate_typed_node("text", node, _depth, count) do
    with :ok <- required_text(node["text"], "text.text", @max_text),
         :ok <- optional_enum(node["role"], @text_roles, "text.role"),
         :ok <- optional_enum(node["tone"], @tones, "text.tone"),
         :ok <- optional_bool(node["muted"], "text.muted"),
         :ok <- optional_bool(node["bold"], "text.bold"),
         :ok <- optional_int_range(node["lines"], 1, 6, "text.lines"),
         :ok <- optional_emphasis(node["emphasis"]) do
      {:ok, count}
    end
  end

  defp validate_typed_node("metric", node, _depth, count) do
    with :ok <- optional_text(node["label"], "metric.label", 120),
         :ok <- required_text_or_number(node["value"], "metric.value"),
         :ok <- optional_text(node["unit"], "metric.unit", 40),
         :ok <- optional_text(node["caption"], "metric.caption", 200),
         :ok <- optional_delta(node["delta"]) do
      {:ok, count}
    end
  end

  defp validate_typed_node("badge", node, _depth, count) do
    with :ok <- required_text(node["label"], "badge.label", 80),
         :ok <- optional_enum(node["status"], @statuses, "badge.status"),
         :ok <- optional_enum(node["tone"], @tones, "badge.tone") do
      {:ok, count}
    end
  end

  defp validate_typed_node("progress", node, _depth, count) do
    with :ok <- optional_text(node["label"], "progress.label", 160),
         :ok <- validate_progress_value(node),
         :ok <- optional_int_range(node["steps"], 2, 12, "progress.steps"),
         :ok <- optional_positive_number(node["max"], "progress.max"),
         :ok <- optional_text(node["valueText"], "progress.valueText", 80),
         :ok <- optional_enum(node["tone"], @tones, "progress.tone") do
      {:ok, count}
    end
  end

  defp validate_typed_node("gauge", node, _depth, count) do
    ends = node["ends"]

    with :ok <- required_text_or_number(node["value"], "gauge.value"),
         :ok <- number_range(node["min"] || 0, node["max"] || 100, "gauge"),
         :ok <- optional_text(node["valueText"], "gauge.valueText", 16),
         :ok <- optional_text(node["label"], "gauge.label", 40),
         :ok <- optional_enum(node["style"], @gauges, "gauge.style"),
         :ok <- optional_enum(node["tone"], @tones, "gauge.tone") do
      if is_nil(ends) or
           (is_list(ends) and length(ends) == 2 and
              Enum.all?(ends, &(is_binary(&1) and String.length(&1) <= 12))) do
        {:ok, count}
      else
        {:error, "view", "gauge.ends must be two labels of at most 12 characters",
         "Pass the words at the scale's start and end, such as [\"4°\", \"12°\"]"}
      end
    end
  end

  defp validate_typed_node("kv", node, _depth, count) do
    items = node["items"]

    cond do
      not is_list(items) or items == [] or length(items) > 24 ->
        {:error, "view", "kv.items must be a list of 1 to 24 entries",
         "Provide 1 to 24 {label, value} items"}

      true ->
        Enum.find_value(items, {:ok, count}, fn
          item when is_map(item) ->
            with :ok <- required_text(item["label"], "kv.items[].label", 160),
                 :ok <- required_text_or_number(item["value"], "kv.items[].value"),
                 :ok <- optional_bool(item["mono"], "kv.items[].mono"),
                 :ok <- optional_enum(item["tone"], @tones, "kv.items[].tone"),
                 :ok <- optional_text(item["badge"], "kv.items[].badge", 80) do
              nil
            end

          _ ->
            {:error, "view", "Each kv item must be an object", "Pass {label, value} objects"}
        end)
    end
  end

  defp validate_typed_node("table", node, {_, path}, count) do
    prefix = if path == "view", do: "table", else: "#{path} (table)"
    cols = node["columns"]
    rows = node["rows"]
    align = node["align"]

    cond do
      not is_list(cols) or cols == [] or length(cols) > 6 ->
        {:error, "view", "table.columns must have 1 to 6 column labels",
         "Pass 1 to 6 column headings"}

      idx = Enum.find_index(cols, &(not is_binary(&1) or String.length(&1) > 80)) ->
        col = Enum.at(cols, idx)
        got = if is_binary(col), do: "#{String.length(col)} characters", else: json_type(col)

        {:error, "view",
         "#{prefix}.columns[#{idx}] must be a string up to 80 characters, got #{got}",
         "Pass plain string column headings such as [\"Name\", \"Status\"], not column objects"}

      not is_list(rows) or length(rows) > 24 ->
        {:error, "view", "table.rows must be a list of at most 24 rows",
         "Keep table rows within 24 entries"}

      not is_nil(align) and
          (not is_list(align) or length(align) != length(cols) or
             not Enum.all?(align, &(&1 in ["left", "center", "right"]))) ->
        {:error, "view", "table.align must match columns length with left/center/right",
         "Align each column with left, center, or right"}

      true ->
        col_count = length(cols)

        Enum.find_value(Enum.with_index(rows), {:ok, count}, fn
          {row, _} when is_list(row) and length(row) == col_count ->
            Enum.find_value(row, nil, &validate_table_cell/1)

          {row, i} ->
            got = if is_list(row), do: "#{length(row)} cells", else: json_type(row)

            {:error, "view", "#{prefix}.rows[#{i}] must have #{col_count} cells, got #{got}",
             "Ensure every row has the same number of cells as columns"}
        end)
    end
  end

  defp validate_typed_node("chart", node, _depth, count) do
    chart_type = node["chart"]
    labels = node["labels"]
    values = node["values"]
    series = node["series"]

    cond do
      chart_type not in @charts ->
        {:error, "view", "chart.chart must be bar, line, or dots",
         "Set chart to \"bar\", \"line\", or \"dots\""}

      not is_list(labels) or labels == [] or length(labels) > 64 or
          not Enum.all?(labels, &(is_binary(&1) and String.length(&1) <= 80)) ->
        {:error, "view", "chart.labels must have 1 to 64 strings (<= 80 chars)",
         "Provide 1 to 64 short axis labels"}

      is_list(values) and is_list(series) ->
        {:error, "view", "chart cannot set both values and series",
         "Use values for a single series or series for multiple series"}

      is_list(values) ->
        if length(values) == length(labels) and Enum.all?(values, &is_number/1) do
          with :ok <- optional_text(node["title"], "chart.title", 160),
               :ok <- optional_text(node["unit"], "chart.unit", 40),
               :ok <- validate_chart_drawing(node) do
            {:ok, count}
          end
        else
          {:error, "view", "chart.values must be numbers matching labels length",
           "Pass one JSON number per label"}
        end

      is_list(series) and series != [] and length(series) <= 4 ->
        with :ok <- optional_text(node["title"], "chart.title", 160),
             :ok <- optional_text(node["unit"], "chart.unit", 40),
             :ok <- validate_chart_drawing(node) do
          Enum.find_value(series, {:ok, count}, fn
            s when is_map(s) ->
              cond do
                not (is_binary(s["name"]) and String.trim(s["name"]) != "" and
                         String.length(s["name"]) <= 80) ->
                  {:error, "view", "Each chart series requires a non-empty name (<= 80 chars)",
                   "Name every series"}

                not (is_list(s["values"]) and length(s["values"]) == length(labels) and
                         Enum.all?(s["values"], &is_number/1)) ->
                  {:error, "view",
                   "Each chart series.values must match labels length with numbers",
                   "Pass one JSON number per label for each series"}

                true ->
                  case optional_enum(s["tone"], @tones, "chart.series[].tone") do
                    :ok -> nil
                    err -> err
                  end
              end

            _ ->
              {:error, "view", "Each chart series must be an object", "Pass {name, values}"}
          end)
        end

      true ->
        {:error, "view", "chart requires values or 1 to 4 series",
         "Provide values matching labels or 1 to 4 named series"}
    end
  end

  defp validate_typed_node("tabs", node, depth, count) do
    items = node["items"]

    with :ok <- required_text(node["id"], "tabs.id", 64),
         :ok <- optional_state_key(node["bind"], "tabs.bind"),
         :ok <- optional_text(node["active"], "tabs.active", 64) do
      cond do
        not is_list(items) or items == [] or length(items) > 8 ->
          {:error, "view", "tabs.items must have 1 to 8 tabs", "Provide 1 to 8 tab items"}

        true ->
          Enum.reduce_while(Enum.with_index(items), {:ok, {count, MapSet.new()}}, fn
            {item, i}, {:ok, {acc, seen}} when is_map(item) ->
              id = item["id"]

              with :ok <- required_text(id, "tabs.items[].id", 64),
                   :ok <- required_text(item["label"], "tabs.items[].label", 80),
                   :ok <- optional_text(item["badge"], "tabs.items[].badge", 40) do
                if MapSet.member?(seen, id) do
                  {:halt,
                   {:error, "view", "Duplicate tab id #{inspect(id)}",
                    "Use unique ids for each tab"}}
                else
                  body = "items[#{i}].body"

                  case validate_children(item["body"], depth, acc, body, "tabs.items[].body") do
                    {:ok, next} -> {:cont, {:ok, {next, MapSet.put(seen, id)}}}
                    err -> {:halt, err}
                  end
                end
              else
                err -> {:halt, err}
              end

            _, _ ->
              {:halt,
               {:error, "view", "Each tab item must be an object with id, label, and body",
                "Pass {id, label, body}"}}
          end)
          |> case do
            {:ok, {final_count, _seen}} -> {:ok, final_count}
            err -> err
          end
      end
    end
  end

  defp validate_typed_node("collapse", node, depth, count) do
    with :ok <- required_text(node["title"], "collapse.title", 200),
         :ok <- optional_text(node["subtitle"], "collapse.subtitle", 200),
         :ok <- optional_bool(node["open"], "collapse.open"),
         :ok <- optional_state_key(node["bind"], "collapse.bind") do
      validate_children(node["body"], depth, count, "body", "collapse.body")
    end
  end

  defp validate_typed_node("toggle", node, _depth, count) do
    with :ok <- required_state_key(node["bind"], "toggle.bind"),
         :ok <- required_text(node["label"], "toggle.label", 200),
         :ok <- optional_text(node["note"], "toggle.note", 300),
         :ok <- optional_enum(node["style"], ~w(switch check), "toggle.style") do
      {:ok, count}
    end
  end

  defp validate_typed_node("slider", node, _depth, count) do
    min_v = node["min"]
    max_v = node["max"]
    step = node["step"]

    with :ok <- required_state_key(node["bind"], "slider.bind"),
         :ok <- required_text(node["label"], "slider.label", 200),
         :ok <- optional_text(node["unit"], "slider.unit", 40) do
      cond do
        not is_number(min_v) or not is_number(max_v) or min_v >= max_v ->
          {:error, "view", "slider requires numeric min < max",
           "Set numeric min strictly less than max"}

        not is_nil(step) and (not is_number(step) or step <= 0) ->
          {:error, "view", "slider.step must be a positive number", "Set step > 0 or omit it"}

        true ->
          {:ok, count}
      end
    end
  end

  defp validate_typed_node("button", node, _depth, count) do
    with :ok <- required_text(node["label"], "button.label", 120),
         :ok <- optional_enum(node["variant"], @variants, "button.variant"),
         :ok <- validate_action(node["action"], "button.action") do
      {:ok, count}
    end
  end

  defp validate_typed_node("link", node, _depth, count) do
    with :ok <- required_text(node["label"], "link.label", 200),
         :ok <- optional_text(node["detail"], "link.detail", 300) do
      if https_resource?(node["href"]) do
        {:ok, count}
      else
        {:error, "view", "link.href must be an HTTPS URL without credentials",
         "Use a real HTTPS URL"}
      end
    end
  end

  defp validate_typed_node("stepper", node, _depth, count) do
    with :ok <- required_state_key(node["bind"], "stepper.bind"),
         :ok <- required_text(node["label"], "stepper.label", 200),
         :ok <- optional_text(node["unit"], "stepper.unit", 40),
         :ok <- number_range(node["min"], node["max"], "stepper"),
         :ok <- optional_positive_number(node["step"], "stepper.step") do
      {:ok, count}
    end
  end

  defp validate_typed_node("segmented", node, _depth, count) do
    options = node["options"]

    with :ok <- required_state_key(node["bind"], "segmented.bind"),
         :ok <- optional_text(node["label"], "segmented.label", 200) do
      cond do
        not is_list(options) or length(options) < 2 or length(options) > 6 ->
          {:error, "view", "segmented.options must have 2 to 6 options",
           "Provide 2 to 6 {value, label} options"}

        true ->
          Enum.reduce_while(options, {:ok, MapSet.new()}, fn
            %{"value" => value} = option, {:ok, seen} ->
              with :ok <- required_text(value, "segmented.options[].value", 64),
                   :ok <- required_text(option["label"], "segmented.options[].label", 80) do
                if MapSet.member?(seen, value),
                  do:
                    {:halt,
                     {:error, "view", "Duplicate segmented value #{inspect(value)}",
                      "Use unique option values"}},
                  else: {:cont, {:ok, MapSet.put(seen, value)}}
              else
                err -> {:halt, err}
              end

            _, _ ->
              {:halt,
               {:error, "view", "Each segmented option must be an object with value and label",
                "Pass {value, label}"}}
          end)
          |> case do
            {:ok, _} -> {:ok, count}
            err -> err
          end
      end
    end
  end

  defp validate_typed_node("diff", node, _depth, count) do
    segments = node["segments"]

    with :ok <- optional_text(node["title"], "diff.title", 160) do
      cond do
        not is_list(segments) or segments == [] or length(segments) > 200 ->
          {:error, "view", "diff.segments must have 1 to 200 segments",
           "Pass [{kind: same|add|del, text}]"}

        Enum.sum(Enum.map(segments, &segment_length/1)) > 16_000 ->
          {:error, "view", "diff text exceeds 16000 characters", "Show the changed passage only"}

        true ->
          Enum.find_value(segments, {:ok, count}, fn
            %{"kind" => kind, "text" => text} when kind in @diff_kinds and is_binary(text) ->
              nil

            _ ->
              {:error, "view", "Each diff segment needs kind same, add, or del and text",
               "Pass {kind, text}"}
          end)
      end
    end
  end

  defp validate_typed_node("range_bar", node, _depth, count) do
    ranges = node["ranges"]
    ticks = node["ticks"]
    {min_v, max_v} = {node["min"], node["max"]}

    with :ok <- optional_text(node["label"], "range_bar.label", 160),
         :ok <- number_range(min_v, max_v, "range_bar") do
      cond do
        not is_list(ranges) or ranges == [] or length(ranges) > 8 ->
          {:error, "view", "range_bar.ranges must have 1 to 8 ranges",
           "Pass [{label?, start, end, tone?}]"}

        not is_nil(ticks) and
            (not is_list(ticks) or length(ticks) > 13 or
               not Enum.all?(ticks, &(is_binary(&1) and String.length(&1) <= 24))) ->
          {:error, "view", "range_bar.ticks must be at most 13 short labels",
           "Pass up to 13 tick labels of at most 24 characters"}

        true ->
          Enum.find_value(ranges, {:ok, count}, fn
            %{"start" => a, "end" => b} = range when is_number(a) and is_number(b) ->
              cond do
                a > b or a < min_v or b > max_v ->
                  {:error, "view", "Each range needs min <= start <= end <= max",
                   "Keep ranges inside min and max"}

                true ->
                  with :ok <- optional_text(range["label"], "range_bar.ranges[].label", 80),
                       :ok <- optional_enum(range["tone"], @tones, "range_bar.ranges[].tone") do
                    nil
                  end
              end

            _ ->
              {:error, "view", "Each range needs numeric start and end", "Pass {start, end}"}
          end)
      end
    end
  end

  defp validate_typed_node("svg", node, _depth, count) do
    shapes = node["shapes"]

    with :ok <- optional_text(node["ariaLabel"], "svg.ariaLabel", 200),
         :ok <- validate_view_box(node["viewBox"]) do
      cond do
        not is_list(shapes) or shapes == [] or length(shapes) > @max_svg_shapes ->
          {:error, "view", "svg.shapes must have 1 to #{@max_svg_shapes} shapes",
           "Draw with at most #{@max_svg_shapes} path, circle, line, rect, polyline, polygon, or text shapes"}

        true ->
          Enum.find_value(shapes, {:ok, count}, fn shape ->
            case validate_svg_shape(shape) do
              :ok -> nil
              err -> err
            end
          end)
      end
    end
  end

  defp validate_typed_node(type, node, {_, path}, _) when type in [nil, ""] do
    keys = node |> Map.keys() |> Enum.sort() |> Enum.take(6) |> Enum.join(", ")

    {:error, "view", "missing required \"type\" at #{path} (keys: #{keys})",
     "Add a valid \"type\" field such as surface, stack, row, kv, table, text, metric, list, or divider"}
  end

  defp validate_typed_node(type, _node, {_, path}, _count) do
    location = if path == "view", do: "", else: " at #{path}"

    {:error, "view", "Unsupported view node type #{inspect(type)}#{location}",
     "Use stack, row, grid, surface, inset, list, divider, text, metric, badge, progress, kv, table, chart, tabs, collapse, toggle, slider, stepper, segmented, button, link, diff, range_bar, gauge, or svg; a card template is html/script with comma.card, not a view node"}
  end

  # A bar of `segments` is filled by them; any other needs its value.
  defp validate_progress_value(%{"segments" => segments} = node) when not is_nil(segments) do
    cond do
      not is_nil(node["steps"]) ->
        {:error, "view", "progress cannot set both steps and segments", "Use one of them"}

      not is_list(segments) or length(segments) not in 2..6 ->
        {:error, "view", "progress.segments must have 2 to 6 parts",
         "Pass [{label, value, tone?}]"}

      true ->
        Enum.find_value(segments, :ok, fn
          %{"value" => value} = segment when is_number(value) and value >= 0 ->
            with :ok <- required_text(segment["label"], "progress.segments[].label", 40),
                 :ok <-
                   optional_text(segment["valueText"], "progress.segments[].valueText", 24),
                 :ok <- optional_enum(segment["tone"], @tones, "progress.segments[].tone") do
              nil
            end

          _ ->
            {:error, "view", "Each progress segment needs a label and a value of 0 or more",
             "Pass {label, value}"}
        end)
    end
  end

  defp validate_progress_value(node),
    do: required_text_or_number(node["value"], "progress.value")

  # What a chart drawn small may add: where its bars start, how tall they could
  # be, the point that matters now, and its colour.
  defp validate_chart_drawing(node) do
    {from, max, highlight, labels} =
      {node["from"], node["max"], node["highlight"], node["labels"]}

    with :ok <- optional_enum(node["tone"], @tones, "chart.tone"),
         :ok <- optional_positive_number(max, "chart.max") do
      cond do
        not is_nil(from) and
            not (node["chart"] == "bar" and is_list(node["values"]) and is_list(from) and
                   length(from) == length(labels) and Enum.all?(from, &is_number/1)) ->
          {:error, "view", "chart.from must hold where each bar of values starts",
           "Pass one JSON number per label, for a bar chart with values"}

        not is_nil(max) and node["chart"] == "line" ->
          {:error, "view", "chart.max is for bars and dots", "Leave max out of a line"}

        not is_nil(highlight) and highlight not in labels ->
          {:error, "view", "chart.highlight must be one of labels",
           "Pass the label of the point that matters now"}

        node["chart"] == "dots" and not is_list(node["values"]) ->
          {:error, "view", "A dots chart takes values, not series", "Pass values"}

        true ->
          :ok
      end
    end
  end

  defp segment_length(%{"text" => text}) when is_binary(text), do: String.length(text)
  defp segment_length(_), do: 0

  defp number_range(min_v, max_v, field) do
    if is_number(min_v) and is_number(max_v) and min_v < max_v do
      :ok
    else
      {:error, "view", "#{field} requires numeric min < max",
       "Set numeric min strictly less than max"}
    end
  end

  defp validate_view_box(value) when is_binary(value) do
    # (a number past float64's range parses to :error, never a crash)
    with [_, x, y, w, h] <- Regex.run(@view_box_re, value),
         {_x, ""} <- Float.parse(x),
         {_y, ""} <- Float.parse(y),
         {w, ""} <- Float.parse(w),
         {h, ""} <- Float.parse(h),
         true <- w > 0 and h > 0 and w <= 4096 and h <= 4096 do
      :ok
    else
      _ -> invalid_view_box()
    end
  end

  defp validate_view_box(_), do: invalid_view_box()

  defp invalid_view_box do
    {:error, "view", "svg.viewBox must be \"minX minY width height\" with sizes up to 4096",
     "Pass a viewBox such as \"0 0 200 120\""}
  end

  @svg_sizes %{"circle" => ~w(r), "rect" => ~w(width height)}

  @svg_numbers %{
    "circle" => ~w(cx cy r),
    "line" => ~w(x1 y1 x2 y2),
    "rect" => ~w(x y width height),
    "text" => ~w(x y)
  }

  defp validate_svg_shape(%{"type" => type} = shape)
       when type in ~w(path circle line rect polyline polygon text) do
    numbers = Map.get(@svg_numbers, type, [])

    with :ok <- svg_numbers(shape, numbers),
         :ok <- svg_sizes(shape, Map.get(@svg_sizes, type, [])),
         :ok <- svg_geometry(type, shape),
         :ok <- optional_enum(shape["tone"], @svg_tones, "svg.shapes[].tone"),
         :ok <- optional_bool(shape["fill"], "svg.shapes[].fill"),
         :ok <- optional_bool(shape["dash"], "svg.shapes[].dash"),
         :ok <- optional_number_in(shape["strokeWidth"], 0, 12, "svg.shapes[].strokeWidth"),
         :ok <- optional_number_in(shape["opacity"], 0, 1, "svg.shapes[].opacity"),
         :ok <- optional_number_in(shape["rx"], 0, 4096, "svg.shapes[].rx") do
      :ok
    end
  end

  defp validate_svg_shape(_) do
    {:error, "view",
     "Each svg shape needs type path, circle, line, rect, polyline, polygon, or text",
     "Pass {type, ...geometry}"}
  end

  defp svg_sizes(shape, keys) do
    if Enum.all?(keys, &(shape[&1] >= 0)),
      do: :ok,
      else:
        {:error, "view", "svg #{shape["type"]} #{Enum.join(keys, ", ")} must not be negative",
         "Pass sizes of 0 or more"}
  end

  defp svg_numbers(shape, keys) do
    if Enum.all?(keys, &is_number(shape[&1])),
      do: :ok,
      else:
        {:error, "view", "svg #{shape["type"]} needs numeric #{Enum.join(keys, ", ")}",
         "Pass numbers in viewBox units"}
  end

  defp svg_geometry("path", %{"d" => d}) when is_binary(d) do
    if Regex.match?(@svg_path_re, d),
      do: :ok,
      else: {:error, "view", "svg path.d holds only path commands and numbers", "Pass a plain d"}
  end

  defp svg_geometry(type, %{"points" => points})
       when type in ["polyline", "polygon"] and is_binary(points) do
    if Regex.match?(@svg_points_re, points),
      do: :ok,
      else: {:error, "view", "svg #{type}.points holds only numbers", "Pass \"x,y x,y\""}
  end

  defp svg_geometry("text", shape) do
    with :ok <- required_text(shape["text"], "svg text.text", 200),
         :ok <- optional_enum(shape["anchor"], @svg_anchors, "svg text.anchor"),
         :ok <- optional_number_in(shape["size"], 6, 48, "svg text.size") do
      :ok
    end
  end

  defp svg_geometry(type, _) when type in ["circle", "line", "rect"], do: :ok

  defp svg_geometry(type, _) do
    {:error, "view", "svg #{type} needs its geometry (d or points)", "Pass d or points"}
  end

  defp optional_number_in(nil, _lo, _hi, _field), do: :ok

  defp optional_number_in(v, lo, hi, _field) when is_number(v) and v >= lo and v <= hi,
    do: :ok

  defp optional_number_in(_v, lo, hi, field),
    do: {:error, "view", "#{field} must be a number from #{lo} to #{hi}", "Use a number in range"}

  defp validate_action(action, field) when is_map(action) do
    action_keys =
      ~w(set toggle inc request openUrl expand refresh)
      |> Enum.filter(&Map.has_key?(action, &1))

    case action_keys do
      ["set"] ->
        entries = action["set"]

        cond do
          not is_map(entries) or map_size(entries) == 0 or map_size(entries) > 16 ->
            {:error, "view", "#{field}.set must set 1 to 16 state keys",
             "Pass a non-empty object of state key/value pairs"}

          true ->
            Enum.find_value(entries, :ok, fn {k, v} ->
              cond do
                not valid_state_key?(k) ->
                  {:error, "view", "Invalid state key #{inspect(k)} in #{field}.set",
                   "Use valid identifier state keys"}

                not valid_scalar?(v) ->
                  {:error, "view", "Invalid scalar value for #{k} in #{field}.set",
                   "Use string, number, boolean, or null"}

                true ->
                  nil
              end
            end)
        end

      ["toggle"] ->
        required_state_key(action["toggle"], "#{field}.toggle")

      ["inc"] ->
        with :ok <- required_state_key(action["inc"], "#{field}.inc") do
          by = action["by"]
          min_v = action["min"]
          max_v = action["max"]

          cond do
            not is_nil(by) and not is_number(by) ->
              {:error, "view", "#{field}.by must be a number", "Pass a numeric step"}

            not is_nil(min_v) and not is_number(min_v) ->
              {:error, "view", "#{field}.min must be a number", "Pass a numeric min"}

            not is_nil(max_v) and not is_number(max_v) ->
              {:error, "view", "#{field}.max must be a number", "Pass a numeric max"}

            is_number(min_v) and is_number(max_v) and min_v > max_v ->
              {:error, "view", "#{field}.min cannot exceed max", "Ensure min <= max"}

            true ->
              :ok
          end
        end

      ["request"] ->
        required_text(action["request"], "#{field}.request", @max_text)

      ["openUrl"] ->
        if https_resource?(action["openUrl"]) do
          :ok
        else
          {:error, "view", "#{field}.openUrl must be an HTTPS URL without credentials",
           "Use a real HTTPS URL"}
        end

      ["expand"] ->
        if action["expand"] == true do
          :ok
        else
          {:error, "view", "#{field}.expand must be true", "Pass {\"expand\": true}"}
        end

      ["refresh"] ->
        if action["refresh"] == true do
          :ok
        else
          {:error, "view", "#{field}.refresh must be true", "Pass {\"refresh\": true}"}
        end

      _ ->
        {:error, "view",
         "#{field} must specify exactly one of set, toggle, inc, request, openUrl, expand, or refresh",
         "Pass a single action object such as {\"toggle\":\"showDetails\"}"}
    end
  end

  defp validate_action(_, field) do
    {:error, "view", "#{field} must be an object",
     "Pass an action object with set, toggle, inc, request, openUrl, expand, or refresh"}
  end

  defp validate_list_items(items, count) do
    if is_list(items) and items != [] and length(items) <= @max_list_items do
      Enum.find_value(items, {:ok, count}, fn item ->
        case validate_list_item(item) do
          :ok -> nil
          error -> error
        end
      end)
    else
      {:error, "view", "list.items must be a list of 1 to #{@max_list_items} entries",
       "Provide 1 to #{@max_list_items} {title, subtitle?, meta?} items"}
    end
  end

  defp validate_list_item(item) when is_map(item) do
    with :ok <- validate_when(item["when"]),
         :ok <- required_text(item["title"], "list.items[].title", 200),
         :ok <- optional_text(item["subtitle"], "list.items[].subtitle", 300),
         :ok <- optional_text(item["lead"], "list.items[].lead", 16),
         :ok <- optional_icon(item["icon"], "list.items[].icon"),
         :ok <- optional_enum(item["status"], @statuses, "list.items[].status"),
         :ok <- optional_people(item["people"], "list.items[].people"),
         :ok <- optional_enum(item["tone"], @tones, "list.items[].tone"),
         :ok <- optional_text(item["meta"], "list.items[].meta", 60),
         :ok <- optional_iso_time(item["at"], "list.items[].at"),
         :ok <- optional_text(item["badge"], "list.items[].badge", 40) do
      if is_nil(item["action"]),
        do: :ok,
        else: validate_action(item["action"], "list.items[].action")
    end
  end

  defp validate_list_item(_) do
    {:error, "view", "Each list item must be an object",
     "Pass {title, subtitle?, lead?, icon?, status?, people?, tone?, meta?, at?, badge?, when?, action?}"}
  end

  defp optional_people(nil, _field), do: :ok

  defp optional_people([_ | _] = people, field) when length(people) <= @max_people do
    if Enum.all?(people, &(is_binary(&1) and String.trim(&1) != "" and String.length(&1) <= 60)),
      do: :ok,
      else: invalid_people(field)
  end

  defp optional_people(_, field), do: invalid_people(field)

  defp invalid_people(field) do
    {:error, "view", "#{field} must be a list of 1 to #{@max_people} names",
     "Pass names such as [\"Lin\", \"Mei\"]; each client draws a face from the name"}
  end

  defp optional_emphasis(nil), do: :ok

  defp optional_emphasis(words) when is_list(words) and length(words) <= @max_emphasis do
    if Enum.all?(words, &(is_binary(&1) and String.trim(&1) != "" and String.length(&1) <= 200)),
      do: :ok,
      else: invalid_emphasis()
  end

  defp optional_emphasis(_), do: invalid_emphasis()

  defp invalid_emphasis do
    {:error, "view", "text.emphasis must be a list of up to #{@max_emphasis} phrases of the text",
     "Pass the exact words to set in ink, such as [\"16 min ago\"]"}
  end

  defp json_type(nil), do: "null"
  defp json_type(v) when is_map(v), do: "object"
  defp json_type(v) when is_list(v), do: "array"
  defp json_type(v) when is_boolean(v), do: "boolean"
  defp json_type(v) when is_number(v), do: "number"
  defp json_type(_), do: "string"

  defp validate_table_cell(cell)
       when is_nil(cell) or is_boolean(cell) or is_number(cell) do
    nil
  end

  defp validate_table_cell(cell) when is_binary(cell) do
    if String.length(cell) <= 500,
      do: nil,
      else: {:error, "view", "table cell text exceeds 500 characters", "Shorten table cells"}
  end

  defp validate_table_cell(cell) when is_map(cell) do
    with :ok <- required_text(cell["text"], "table cell text", 500),
         :ok <- optional_enum(cell["tone"], @tones, "table cell tone"),
         :ok <- optional_bool(cell["mono"], "table cell mono"),
         :ok <- optional_text(cell["badge"], "table cell badge", 80) do
      nil
    end
  end

  defp validate_table_cell(_) do
    {:error, "view", "Invalid table cell value",
     "Use string, number, boolean, null, or {text, tone?, mono?, badge?}"}
  end

  defp optional_delta(nil), do: :ok

  defp optional_delta(delta) when is_map(delta) do
    with :ok <- required_text(delta["value"], "metric.delta.value", 80),
         :ok <- optional_enum(delta["direction"], @directions, "metric.delta.direction"),
         :ok <- optional_bool(delta["good"], "metric.delta.good") do
      :ok
    end
  end

  defp optional_delta(_),
    do: {:error, "view", "metric.delta must be an object", "Pass {value, direction?, good?}"}

  defp validate_when(nil), do: :ok

  defp validate_when(when_expr) when is_binary(when_expr) do
    trimmed = String.trim(when_expr)

    cond do
      trimmed == "" or String.length(trimmed) > 80 ->
        {:error, "view", "when condition must be 1 to 80 characters",
         "Use key, !key, key=val, or key!=val"}

      String.starts_with?(trimmed, ["$", "!$"]) ->
        validate_size_condition(trimmed)

      String.contains?(trimmed, "!=") ->
        [key | _] = String.split(trimmed, "!=", parts: 2)
        if valid_state_key?(String.trim(key)), do: :ok, else: invalid_when(when_expr)

      String.contains?(trimmed, "=") ->
        [key | _] = String.split(trimmed, "=", parts: 2)
        if valid_state_key?(String.trim(key)), do: :ok, else: invalid_when(when_expr)

      String.starts_with?(trimmed, "!") ->
        if valid_state_key?(trimmed |> String.slice(1..-1//1) |> String.trim()),
          do: :ok,
          else: invalid_when(when_expr)

      true ->
        if valid_state_key?(trimmed), do: :ok, else: invalid_when(when_expr)
    end
  end

  defp validate_when(other), do: invalid_when(other)

  # `$size` always names sizes: a bare `$size` or an unknown one would hide or
  # show the node everywhere.
  defp validate_size_condition(condition) do
    case size_condition(condition) do
      {_operator, sizes} ->
        uniq_sizes = Enum.uniq(sizes)

        if length(sizes) == length(uniq_sizes) and length(uniq_sizes) < length(@sizes) and
             Enum.all?(uniq_sizes, &(&1 in @sizes)),
           do: :ok,
           else: invalid_size_condition(condition)

      _ ->
        invalid_size_condition(condition)
    end
  end

  defp invalid_size_condition(condition) do
    {:error, "view", "Invalid $size condition #{inspect(condition)}",
     "Use $size=medium, $size=large|expanded, or $size!=small with #{Enum.join(@sizes, ", ")}"}
  end

  defp invalid_when(val) do
    {:error, "view", "Invalid when condition #{inspect(val)}",
     "Use key, !key, key=val, or key!=val"}
  end

  defp required_text(val, field, max_len) do
    if is_binary(val) and String.trim(val) != "" and String.length(val) <= max_len do
      :ok
    else
      {:error, "view", "#{field} must be non-empty text (<= #{max_len} chars)",
       "Provide a short non-empty string for #{field}"}
    end
  end

  defp optional_text(nil, _field, _max_len), do: :ok

  defp optional_text(val, field, max_len) do
    if is_binary(val) and String.length(val) <= max_len do
      :ok
    else
      {:error, "view", "#{field} must be text (<= #{max_len} chars)", "Use a shorter string"}
    end
  end

  defp required_text_or_number(val, _field) when is_number(val), do: :ok

  defp required_text_or_number(val, field) when is_binary(val) do
    len = String.length(val)

    cond do
      String.trim(val) == "" ->
        {:error, "view", "#{field} must be non-empty text or a number",
         "Provide a number or non-empty string"}

      len > 400 ->
        {:error, "view", "#{field} has #{len} chars (must be <= 400 chars)",
         "Shorten the value or move long explanations to a text node"}

      true ->
        :ok
    end
  end

  defp required_text_or_number(_val, field) do
    {:error, "view", "#{field} must be text or a number", "Provide a number or string"}
  end

  defp optional_positive_number(nil, _field), do: :ok
  defp optional_positive_number(val, _field) when is_number(val) and val > 0, do: :ok

  defp optional_positive_number(_val, field),
    do: {:error, "view", "#{field} must be a positive number", "Pass a number > 0"}

  defp optional_int_range(nil, _min, _max, _field), do: :ok

  defp optional_int_range(val, min_v, max_v, _field)
       when is_integer(val) and val >= min_v and val <= max_v,
       do: :ok

  defp optional_int_range(_val, min_v, max_v, field) do
    {:error, "view", "#{field} must be an integer from #{min_v} to #{max_v}",
     "Use an integer between #{min_v} and #{max_v}"}
  end

  defp optional_bool(nil, _field), do: :ok
  defp optional_bool(val, _field) when is_boolean(val), do: :ok

  defp optional_bool(_val, field),
    do: {:error, "view", "#{field} must be true or false", "Use a boolean"}

  defp optional_enum(nil, _allowed, _field), do: :ok

  defp optional_enum(val, allowed, field) do
    if val in allowed do
      :ok
    else
      {:error, "view", "#{field} must be one of #{Enum.join(allowed, ", ")}",
       "Use one of: #{Enum.join(allowed, ", ")}"}
    end
  end

  defp optional_iso_time(nil, _field), do: :ok

  defp optional_iso_time(val, field) when is_binary(val) do
    case DateTime.from_iso8601(val) do
      {:ok, _, _} ->
        :ok

      _ ->
        {:error, "view", "#{field} must be an ISO-8601 timestamp with timezone",
         "Pass an ISO timestamp such as 2026-10-21T09:00:00Z"}
    end
  end

  defp optional_iso_time(_val, field) do
    {:error, "view", "#{field} must be an ISO-8601 timestamp",
     "Pass an ISO timestamp such as 2026-10-21T09:00:00Z"}
  end

  defp required_state_key(val, field) do
    if valid_state_key?(val) do
      :ok
    else
      {:error, "view", "#{field} must be a valid state key",
       "Use an identifier matching [a-zA-Z_][a-zA-Z0-9_.]{0,63}"}
    end
  end

  defp optional_state_key(nil, _field), do: :ok
  defp optional_state_key(val, field), do: required_state_key(val, field)

  # `__proto__` would change a JavaScript client's state object instead of setting a key.
  defp valid_state_key?("__proto__"), do: false
  defp valid_state_key?(key) when is_binary(key), do: Regex.match?(@state_key_re, key)
  defp valid_state_key?(_), do: false

  defp valid_scalar?(v) when is_nil(v) or is_boolean(v) or is_number(v), do: true
  defp valid_scalar?(v) when is_binary(v), do: String.length(v) <= @max_text
  defp valid_scalar?(_), do: false

  defp optional_icon(nil, _field), do: :ok

  defp optional_icon(val, field) when is_binary(val) do
    normalized =
      case val |> String.trim() |> String.downcase() |> String.replace(~r/[\s_]+/, "-") do
        s when s in ["stillfail", "still.fail", "still-fail"] -> "monoid"
        other -> other
      end

    if val in @icons or normalized in @icons or valid_public_https_icon_url?(val) do
      :ok
    else
      {:error, "view", "#{field} must be a supported icon name or a public HTTPS URL",
       "Use a built-in icon/brand name or a public https:// icon URL"}
    end
  end

  defp optional_icon(_val, field) do
    {:error, "view", "#{field} must be a supported icon name or a public HTTPS URL",
     "Use a built-in icon/brand name or a public https:// icon URL"}
  end

  @doc "Returns true when `value` is a bounded, public HTTPS icon URL."
  @spec valid_public_https_icon_url?(term()) :: boolean()
  def valid_public_https_icon_url?(value) when is_binary(value) do
    byte_size(value) <= 512 and
      not String.contains?(value, "\\") and
      not Regex.match?(~r/[\s\x00-\x1f\x7f]/, value) and
      case URI.new(value) do
        {:ok, %URI{scheme: "https", host: host, userinfo: nil}}
        when is_binary(host) and host != "" ->
          public_icon_host?(host)

        _ ->
          false
      end
  end

  def valid_public_https_icon_url?(_), do: false

  defp public_icon_host?(host) do
    down = String.downcase(host)

    cond do
      down == "" or String.ends_with?(down, ".") ->
        false

      down == "localhost" or String.ends_with?(down, ".localhost") or
        String.ends_with?(down, ".local") or String.ends_with?(down, ".internal") ->
        false

      true ->
        case :inet.parse_strict_address(String.to_charlist(down)) do
          {:ok, ip} ->
            public_ip?(ip)

          {:error, _} ->
            last_label = down |> String.split(".") |> List.last()

            if is_binary(last_label) and Regex.match?(~r/^(\d+|0x[0-9a-f]+)$/i, last_label) do
              false
            else
              String.contains?(down, ".")
            end
        end
    end
  end

  defp public_ip?({0, _, _, _}), do: false
  defp public_ip?({10, _, _, _}), do: false
  defp public_ip?({100, b, _, _}) when b >= 64 and b <= 127, do: false
  defp public_ip?({127, _, _, _}), do: false
  defp public_ip?({169, 254, _, _}), do: false
  defp public_ip?({172, b, _, _}) when b >= 16 and b <= 31, do: false
  defp public_ip?({192, 168, _, _}), do: false
  defp public_ip?({a, _, _, _}) when a >= 224, do: false
  defp public_ip?({_, _, _, _}), do: true
  defp public_ip?({0, 0, 0, 0, 0, 0, 0, 0}), do: false
  defp public_ip?({0, 0, 0, 0, 0, 0, 0, 1}), do: false
  defp public_ip?({0, 0, 0, 0, 0, 0xFFFF, _, _}), do: false
  defp public_ip?({a, _, _, _, _, _, _, _}) when a >= 0xFC00 and a <= 0xFDFF, do: false
  defp public_ip?({a, _, _, _, _, _, _, _}) when a >= 0xFE80 and a <= 0xFEBF, do: false
  defp public_ip?({a, _, _, _, _, _, _, _}) when a >= 0xFF00, do: false
  defp public_ip?({_, _, _, _, _, _, _, _}), do: true
  defp public_ip?(_), do: false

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
end
