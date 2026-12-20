defmodule SalixAgent.Tools.DynamicUIView do
  @moduledoc """
  Strict structural validator and title extractor for declarative Generative UI
  view trees (`version: 4`, `payload.view`).
  """

  @max_nodes 500
  @max_depth 20
  @max_state_keys 128
  @max_state_bytes 32 * 1024
  @max_text 4000
  @state_key_re ~r/^[a-zA-Z_][a-zA-Z0-9_.]{0,63}$/
  @tones ~w(neutral brand success warning error)
  @gaps ~w(xs sm md lg)
  @aligns ~w(start center end stretch)
  @row_aligns ~w(start center end)
  @justifies ~w(start between end)
  @text_roles ~w(title heading body caption mono)
  @variants ~w(primary secondary ghost)
  @directions ~w(up down flat)
  @diff_kinds ~w(same add del)
  @svg_tones ~w(neutral muted brand success warning error)
  @svg_anchors ~w(start middle end)
  @max_svg_shapes 64
  @svg_path_re ~r/^[MmLlHhVvCcSsQqTtAaZz0-9eE+\-.,\s]{1,2000}$/
  @svg_points_re ~r/^[0-9eE+\-.,\s]{1,2000}$/
  @view_box_re ~r/^\s*(-?\d+(?:\.\d+)?)\s+(-?\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s*$/

  @spec validate(term(), term()) :: :ok | {:error, String.t(), String.t(), String.t()}
  def validate(view, state) when is_map(view) do
    with :ok <- validate_state(state),
         {:ok, _count} <- validate_node(view, 0, 0) do
      :ok
    end
  end

  def validate(_view, _state) do
    {:error, "view", "view must be a JSON object with a type field",
     "Pass a declarative view node such as {\"type\":\"surface\",\"children\":[...]}"}
  end

  @spec extract_title(term()) :: String.t() | nil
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

  defp validate_node(_node, depth, _count) when depth > @max_depth do
    {:error, "view", "The UI tree exceeds depth #{@max_depth}", "Flatten nested containers"}
  end

  defp validate_node(_node, _depth, count) when count >= @max_nodes do
    {:error, "view", "The UI tree exceeds #{@max_nodes} nodes", "Reduce the number of nodes"}
  end

  defp validate_node(node, depth, count) when is_map(node) do
    with :ok <- validate_when(node["when"]) do
      validate_typed_node(node["type"], node, depth, count + 1)
    end
  end

  defp validate_node(_node, _depth, _count) do
    {:error, "view", "Each view node must be a JSON object", "Pass an object with a valid type"}
  end

  defp validate_children(children, depth, count, field_name \\ "children")

  defp validate_children(children, depth, count, _field_name) when is_list(children) do
    Enum.reduce_while(children, {:ok, count}, fn child, {:ok, acc} ->
      case validate_node(child, depth + 1, acc) do
        {:ok, next} -> {:cont, {:ok, next}}
        error -> {:halt, error}
      end
    end)
  end

  defp validate_children(_children, _depth, _count, field_name) do
    {:error, "view", "#{field_name} must be a list of nodes",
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
         :ok <- optional_text(node["source"], "surface.source", 120),
         :ok <- optional_iso_time(node["observedAt"], "surface.observedAt") do
      validate_children(node["children"], depth, count)
    end
  end

  defp validate_typed_node("divider", _node, _depth, count), do: {:ok, count}

  defp validate_typed_node("text", node, _depth, count) do
    with :ok <- required_text(node["text"], "text.text", @max_text),
         :ok <- optional_enum(node["role"], @text_roles, "text.role"),
         :ok <- optional_enum(node["tone"], @tones, "text.tone"),
         :ok <- optional_bool(node["muted"], "text.muted"),
         :ok <- optional_bool(node["bold"], "text.bold") do
      {:ok, count}
    end
  end

  defp validate_typed_node("metric", node, _depth, count) do
    with :ok <- required_text(node["label"], "metric.label", 120),
         :ok <- required_text_or_number(node["value"], "metric.value"),
         :ok <- optional_text(node["unit"], "metric.unit", 40),
         :ok <- optional_text(node["caption"], "metric.caption", 200),
         :ok <- optional_delta(node["delta"]) do
      {:ok, count}
    end
  end

  defp validate_typed_node("badge", node, _depth, count) do
    with :ok <- required_text(node["label"], "badge.label", 80),
         :ok <- optional_enum(node["tone"], @tones, "badge.tone") do
      {:ok, count}
    end
  end

  defp validate_typed_node("progress", node, _depth, count) do
    with :ok <- optional_text(node["label"], "progress.label", 160),
         :ok <- required_text_or_number(node["value"], "progress.value"),
         :ok <- optional_positive_number(node["max"], "progress.max"),
         :ok <- optional_text(node["valueText"], "progress.valueText", 80),
         :ok <- optional_enum(node["tone"], @tones, "progress.tone") do
      {:ok, count}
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

  defp validate_typed_node("table", node, _depth, count) do
    cols = node["columns"]
    rows = node["rows"]
    align = node["align"]

    cond do
      not is_list(cols) or cols == [] or length(cols) > 6 ->
        {:error, "view", "table.columns must have 1 to 6 column labels",
         "Pass 1 to 6 column headings"}

      not Enum.all?(cols, &(is_binary(&1) and String.length(&1) <= 80)) ->
        {:error, "view", "table.columns entries must be strings up to 80 characters",
         "Use short column headings"}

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

        Enum.find_value(rows, {:ok, count}, fn
          row when is_list(row) and length(row) == col_count ->
            Enum.find_value(row, nil, &validate_table_cell/1)

          _ ->
            {:error, "view", "Each table row must have #{col_count} cells matching columns",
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
      chart_type not in ["bar", "line"] ->
        {:error, "view", "chart.chart must be bar or line", "Set chart to \"bar\" or \"line\""}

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
               :ok <- optional_text(node["unit"], "chart.unit", 40) do
            {:ok, count}
          end
        else
          {:error, "view", "chart.values must be numbers matching labels length",
           "Pass one JSON number per label"}
        end

      is_list(series) and series != [] and length(series) <= 4 ->
        with :ok <- optional_text(node["title"], "chart.title", 160),
             :ok <- optional_text(node["unit"], "chart.unit", 40) do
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
          Enum.reduce_while(items, {:ok, {count, MapSet.new()}}, fn
            item, {:ok, {acc, seen}} when is_map(item) ->
              id = item["id"]

              with :ok <- required_text(id, "tabs.items[].id", 64),
                   :ok <- required_text(item["label"], "tabs.items[].label", 80),
                   :ok <- optional_text(item["badge"], "tabs.items[].badge", 40) do
                if MapSet.member?(seen, id) do
                  {:halt,
                   {:error, "view", "Duplicate tab id #{inspect(id)}",
                    "Use unique ids for each tab"}}
                else
                  case validate_children(item["body"], depth, acc, "tabs.items[].body") do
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
      validate_children(node["body"], depth, count, "collapse.body")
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
         :ok <- validate_action(node["action"]) do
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

  defp validate_typed_node(type, _node, _depth, _count) do
    {:error, "view", "Unsupported view node type #{inspect(type)}",
     "Use stack, row, grid, surface, divider, text, metric, badge, progress, kv, table, chart, tabs, collapse, toggle, slider, stepper, segmented, button, link, diff, range_bar, or svg; a card template is html/script with comma.card, not a view node"}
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

  defp validate_action(action) when is_map(action) do
    action_keys =
      ~w(set toggle inc request openUrl)
      |> Enum.filter(&Map.has_key?(action, &1))

    case action_keys do
      ["set"] ->
        entries = action["set"]

        cond do
          not is_map(entries) or map_size(entries) == 0 or map_size(entries) > 16 ->
            {:error, "view", "button.action.set must set 1 to 16 state keys",
             "Pass a non-empty object of state key/value pairs"}

          true ->
            Enum.find_value(entries, :ok, fn {k, v} ->
              cond do
                not valid_state_key?(k) ->
                  {:error, "view", "Invalid state key #{inspect(k)} in button.action.set",
                   "Use valid identifier state keys"}

                not valid_scalar?(v) ->
                  {:error, "view", "Invalid scalar value for #{k} in button.action.set",
                   "Use string, number, boolean, or null"}

                true ->
                  nil
              end
            end)
        end

      ["toggle"] ->
        required_state_key(action["toggle"], "button.action.toggle")

      ["inc"] ->
        with :ok <- required_state_key(action["inc"], "button.action.inc") do
          by = action["by"]
          min_v = action["min"]
          max_v = action["max"]

          cond do
            not is_nil(by) and not is_number(by) ->
              {:error, "view", "button.action.by must be a number", "Pass a numeric step"}

            not is_nil(min_v) and not is_number(min_v) ->
              {:error, "view", "button.action.min must be a number", "Pass a numeric min"}

            not is_nil(max_v) and not is_number(max_v) ->
              {:error, "view", "button.action.max must be a number", "Pass a numeric max"}

            is_number(min_v) and is_number(max_v) and min_v > max_v ->
              {:error, "view", "button.action.min cannot exceed max", "Ensure min <= max"}

            true ->
              :ok
          end
        end

      ["request"] ->
        required_text(action["request"], "button.action.request", @max_text)

      ["openUrl"] ->
        if https_resource?(action["openUrl"]) do
          :ok
        else
          {:error, "view", "button.action.openUrl must be an HTTPS URL without credentials",
           "Use a real HTTPS URL"}
        end

      _ ->
        {:error, "view",
         "button.action must specify exactly one of set, toggle, inc, request, or openUrl",
         "Pass a single action object such as {\"toggle\":\"showDetails\"}"}
    end
  end

  defp validate_action(_) do
    {:error, "view", "button.action must be an object",
     "Pass an action object with set, toggle, inc, request, or openUrl"}
  end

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
    if String.trim(val) != "" and String.length(val) <= 400 do
      :ok
    else
      {:error, "view", "#{field} must be non-empty text or a number",
       "Provide a number or non-empty string"}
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
       "Use an identifier matching [a-zA-Z_][a-zA-Z0-9_.-]{0,63}"}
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
