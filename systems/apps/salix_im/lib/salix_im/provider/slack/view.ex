defmodule SalixIM.Provider.Slack.View do
  @moduledoc """
  Classic Slack Block Kit renderer for platform-neutral Comma `view` trees
  (`SalixStore.DynamicUIView`). Emits only mature non-interactive blocks
  (`header`, `section`, `context`, `divider`, `rich_text`, `table`) with zero
  `action_id`; decisions stay on `question` (`button.action.request` is
  rejected).
  """

  alias SalixStore.DynamicUIView

  @max_blocks 50
  @header_limit 150
  @section_limit 3_000
  @field_limit 2_000
  @max_fields 10
  @context_limit 2_000
  @url_limit 3_000
  @table_char_limit 10_000
  @fallback_limit 4_000
  @state_key_regex ~r/^[a-zA-Z_][a-zA-Z0-9_.]{0,63}$/
  @truncation_notice "… (additional content omitted to fit Slack's block limit)"
  @request_error "button.action.request is not supported in Slack view; use the question parameter for decisions and prompts"
  @url_error "URL must be a valid HTTPS URL without credentials"
  @link_limit_error "link exceeds Slack's 3000-character section limit"
  @diff_styles %{"del" => %{"strike" => true}, "add" => %{"bold" => true}}
  @delta_arrows %{"up" => "↑ ", "down" => "↓ ", "flat" => "→ "}
  @status_marks %{
    "done" => "✅",
    "active" => "🔄",
    "waiting" => "⏳",
    "failed" => "❌",
    "todo" => "⚪"
  }

  @spec parameter() :: map()
  def parameter do
    %{
      "type" => "object",
      "description" =>
        "Optional declarative Comma UI view tree (surface, inset, stack, row, grid, divider, text, metric, badge, progress, gauge, kv, list, table, chart, diff, range_bar, tabs, collapse, link, button with openUrl). " <>
          "Prefer passing view (with a short notification summary in text) for multi-item status/alert briefings, metric comparisons, tables, or structured multi-section summaries; use plain text alone for routine short notices or one-line replies. " <>
          "Rendered with classic Slack Block Kit blocks (header, section, context, divider, rich_text, table); optional state supplies when conditions and {key} interpolation (with {{ and }} literal brace escapes). " <>
          "Never pass raw Slack Block Kit JSON. button.action.request is rejected; reserve question strictly for blocking human decisions. " <>
          "Core node fields: surface {type, title?, subtitle?, children}, kv {type, items: [{label, value}]}, metric {type, label, value, unit?, caption?}, table {type, columns: [\"Col\", ...], rows: [[\"cell\", ...]]}, text {type, text, role?}, divider {type}. " <>
          ~s(Example: {"type":"surface","title":"Ops Status","children":[{"type":"kv","items":[{"label":"Service","value":"Degraded"}]},{"type":"divider"},{"type":"text","text":"Next step"}]}.)
    }
  end

  @spec state_parameter() :: map()
  def state_parameter do
    %{
      "type" => "object",
      "description" =>
        "Optional scalar key-value state object for declarative view rendering (when conditions and {key} interpolation with {{ and }} literal brace escapes; arithmetic expressions are not evaluated)."
    }
  end

  @spec render(term(), term(), keyword()) ::
          {:ok, %{text: String.t(), blocks: [map()]}} | {:error, String.t()}
  def render(view, state \\ nil, opts \\ []) do
    max_blocks = Keyword.get(opts, :max_blocks, @max_blocks)
    view = DynamicUIView.complete(view)

    with :ok <- validate(view, state),
         :ok <- reject_request_actions(view),
         {:ok, acc} <- render_node(view, state, %{blocks: [], fallback: [], table?: false}) do
      fallback = build_fallback(acc.fallback)
      blocks = acc.blocks |> Enum.reverse() |> coalesce()

      blocks =
        if blocks == [],
          do: chunk_blocks(fallback, @context_limit, &context_block/1),
          else: blocks

      {:ok, %{text: fallback, blocks: cap_blocks(blocks, max_blocks)}}
    end
  end

  @spec resolve_summary(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def resolve_summary(explicit_text, fallback)
      when is_binary(explicit_text) and is_binary(fallback) do
    summary = String.trim(explicit_text)

    cond do
      summary == "" -> {:ok, fallback}
      cp_len(summary) <= @fallback_limit -> {:ok, summary}
      true -> {:error, "text exceeds Slack's 4,000-character limit when used with view"}
    end
  end

  @spec cap_blocks([map()], integer()) :: [map()]
  def cap_blocks(blocks, budget) when is_list(blocks) and is_integer(budget) do
    notice = context_block(@truncation_notice)

    cond do
      budget <= 0 -> []
      length(blocks) <= budget -> blocks
      budget == 1 -> [notice]
      true -> (blocks |> Enum.reject(&(&1 == notice)) |> Enum.take(budget - 1)) ++ [notice]
    end
  end

  defp validate(view, state) do
    case DynamicUIView.validate(view, state, :drawn) do
      :ok -> :ok
      {:error, _field, msg, hint} -> {:error, "invalid view: #{msg}. #{hint}"}
    end
  end

  defp reject_request_actions(%{"type" => "button", "action" => %{"request" => _}}),
    do: {:error, @request_error}

  defp reject_request_actions(%{"type" => "list", "items" => items}) do
    if Enum.any?(items, &match?(%{"action" => %{"request" => _}}, &1)),
      do: {:error, @request_error},
      else: :ok
  end

  defp reject_request_actions(%{} = node) do
    Enum.reduce_while(DynamicUIView.child_nodes(node), :ok, fn c, :ok ->
      case reject_request_actions(c) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp reject_request_actions(_), do: :ok

  defp render_node(node, state, acc) when is_map(node),
    do:
      if(visible?(node, state), do: render_type(node["type"], node, state, acc), else: {:ok, acc})

  defp render_all(nodes, state, acc) do
    Enum.reduce_while(nodes || [], {:ok, acc}, fn child, {:ok, cur} ->
      case render_node(child, state, cur) do
        {:ok, next} -> {:cont, {:ok, next}}
        err -> {:halt, err}
      end
    end)
  end

  defp render_type("surface", n, s, acc) do
    title = val_str(n["title"], s)
    badge = val_str(n["badge"], s)

    sub =
      join(
        [
          with_status(n["status"], if(badge != "", do: "[#{badge}]", else: "")),
          val_str(n["subtitle"], s),
          val_str(n["meta"], s),
          names(n["people"], s)
        ],
        " · "
      )

    foot = join([val_str(n["source"], s), val_str(n["observedAt"], s)], " · ")
    head = if(title != "", do: title_blocks(title), else: []) ++ context_blocks(sub)

    with {:ok, acc} <- render_all(n["children"], s, emit(acc, head, join([title, sub], "\n"))) do
      {:ok, emit(acc, context_blocks(foot), foot)}
    end
  end

  defp render_type("collapse", n, s, acc) do
    h = join([val_str(n["title"], s), val_str(n["subtitle"], s)], " — ")
    render_all(n["body"], s, emit(acc, if(h != "", do: bold_sections(h), else: []), h))
  end

  defp render_type(kind, n, s, acc) when kind in ["stack", "row", "grid", "inset"],
    do: render_all(n["children"], s, acc)

  defp render_type("divider", _, _, acc), do: {:ok, emit(acc, [%{"type" => "divider"}], nil)}

  defp render_type("text", n, s, acc) do
    t = val_str(n["text"], s)

    blocks =
      cond do
        n["role"] == "title" -> title_blocks(t)
        n["role"] == "heading" or n["bold"] == true -> bold_sections(t)
        n["role"] in ["caption", "label"] or n["muted"] == true -> context_blocks(t)
        n["role"] == "mono" -> mono_sections(t)
        true -> sections(esc(t))
      end

    {:ok, emit(acc, blocks, t)}
  end

  defp render_type("metric", n, s, acc) do
    {label, cap} = {val_str(n["label"], s), val_str(n["caption"], s)}
    val = figure_words(n["value"], val_str(n["unit"], s), s)

    delta =
      case n["delta"] do
        %{"value" => v} = d -> Map.get(@delta_arrows, d["direction"], "") <> val_str(v, s)
        _ -> ""
      end

    detail = join([val, delta], "  ")
    cap_md = if cap != "", do: "\n_#{esc(cap)}_", else: ""
    head = if label == "", do: "*#{esc(detail)}*", else: "*#{esc(label)}*\n#{esc(detail)}"
    field = mrkdwn(head <> cap_md, @field_limit)

    {:ok,
     emit(
       acc,
       [{:metric_field, field}],
       join([label, detail], ": ") <> if(cap != "", do: " (#{cap})", else: "")
     )}
  end

  defp render_type("badge", n, s, acc) do
    l = with_status(n["status"], val_str(n["label"], s))
    {:ok, emit(acc, [{:badge, l}], "[#{l}]")}
  end

  defp render_type("progress", %{"segments" => [_ | _] = segments} = n, s, acc) do
    head = join([val_str(n["label"], s), val_str(n["valueText"], s)], ": ")

    parts =
      Enum.map_join(segments, "  ·  ", fn part ->
        value =
          if part["valueText"], do: val_str(part["valueText"], s), else: group(part["value"])

        "#{val_str(part["label"], s)} #{value}"
      end)

    line = join([if(head != "", do: "*#{esc(head)}*"), esc(parts)], "\n")
    {:ok, emit(acc, sections(line), join([head, parts], " — "))}
  end

  defp render_type(kind, n, s, acc) when kind in ["progress", "gauge"] do
    {min_v, max_v} = {if(kind == "gauge", do: n["min"] || 0, else: 0), n["max"] || 100}
    {label, val, vt} = {val_str(n["label"], s), n["value"], val_str(n["valueText"], s)}

    {bar, disp} =
      if is_number(val) and is_number(max_v) and max_v > min_v do
        r = (val - min_v) |> Kernel./(max_v - min_v) |> max(0.0) |> min(1.0)
        f = round(r * 10)

        {String.duplicate("█", f) <> String.duplicate("░", 10 - f),
         if(vt != "", do: vt, else: "#{round(r * 100)}%")}
      else
        {nil, if(vt != "", do: vt, else: val_str(val, s))}
      end

    line =
      join([if(label != "", do: "*#{esc(label)}*"), if(bar, do: "`#{bar}`"), esc(disp)], "  ")

    {:ok, emit(acc, sections(line), join([label, disp], ": "))}
  end

  defp render_type("kv", n, s, acc) do
    items = n["items"] || []

    blocks =
      items
      |> Enum.map(fn it ->
        {l, raw, b} = {val_str(it["label"], s), val_str(it["value"], s), val_str(it["badge"], s)}
        v = if it["mono"] == true, do: "`#{code_esc(raw)}`", else: esc(raw)

        mrkdwn(
          "*#{esc(l)}*\n#{v}" <> if(b != "", do: " · `#{code_esc(b)}`", else: ""),
          @field_limit
        )
      end)
      |> Enum.chunk_every(@max_fields)
      |> Enum.map(&%{"type" => "section", "fields" => &1})

    fb = Enum.map_join(items, "\n", &"#{val_str(&1["label"], s)}: #{val_str(&1["value"], s)}")
    {:ok, emit(acc, blocks, fb)}
  end

  defp render_type("list", n, s, acc) do
    n["items"]
    |> Enum.filter(&visible?(&1, s))
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, acc}, fn {it, step}, {:ok, cur} ->
      title = val_str(it["title"], s)
      lead = val_str(it["lead"], s)

      {mark, plain_mark} =
        case {@status_marks[it["status"]], n["marker"]} do
          {mark, _} when is_binary(mark) -> {mark, mark}
          {_, "number"} -> {"#{step}.", "#{step}."}
          _ -> {"•", "-"}
        end

      badge = val_str(it["badge"], s)

      detail =
        join(
          [
            val_str(it["subtitle"], s),
            val_str(it["meta"], s),
            val_str(it["at"], s),
            names(it["people"], s)
          ],
          " · "
        )

      with {:ok, title_md} <- list_item_title(it["action"], title) do
        line =
          "#{mark} #{if(lead != "", do: "#{esc(lead)}  ")}#{title_md}" <>
            if(badge != "", do: " `#{code_esc(badge)}`", else: "") <>
            if(detail != "", do: "\n    #{esc(detail)}", else: "")

        {:cont,
         {:ok,
          emit(cur, sections(line), join([join([plain_mark, lead, title], " "), detail], " — "))}}
      else
        err -> {:halt, err}
      end
    end)
  end

  defp render_type("table", n, s, acc) do
    cols = Enum.map(n["columns"] || [], &val_str(&1, s))
    rows = Enum.map(n["rows"] || [], fn row -> Enum.map(row, &table_cell(&1, s)) end)
    {:ok, render_table_data(cols, rows, n["align"] || [], nil, acc)}
  end

  defp render_type("chart", n, s, acc) do
    {title, unit, labels} =
      {val_str(n["title"], s), val_str(n["unit"], s),
       Enum.map(n["labels"] || [], &val_str(&1, s))}

    series =
      case n do
        %{"values" => vs} when is_list(vs) ->
          name = Enum.find([title, unit], &(&1 != "" and cp_len(&1) <= 30)) || "Value"
          [{name, vs}]

        %{"series" => ss} when is_list(ss) ->
          Enum.map(ss, &{val_str(&1["name"], s), &1["values"] || []})

        _ ->
          []
      end

    cols = ["Category" | Enum.map(series, &elem(&1, 0))]

    rows =
      Enum.with_index(labels, fn l, i ->
        [
          {normalize_cell_text(l), false}
          | Enum.map(series, fn {_, vs} ->
              {figure_words(Enum.at(vs, i), unit, s), false}
            end)
        ]
      end)

    {:ok,
     render_table_data(
       cols,
       rows,
       ["left" | List.duplicate("right", length(series))],
       if(title != "", do: title),
       acc
     )}
  end

  defp render_type("diff", n, s, acc) do
    {title, segs} = {val_str(n["title"], s), n["segments"] || []}
    acc = if title != "", do: emit(acc, bold_sections(title), title), else: acc

    elems =
      for seg <- segs, part <- chunk_text(val_str(seg["text"], s), @section_limit) do
        maybe_put(
          %{"type" => "text", "text" => part},
          "style",
          Map.get(@diff_styles, seg["kind"])
        )
      end

    elems = if elems == [], do: [%{"type" => "text", "text" => "—"}], else: elems

    blocks =
      Enum.map(
        chunk_rich(elems, @section_limit),
        &%{
          "type" => "rich_text",
          "elements" => [%{"type" => "rich_text_section", "elements" => &1}]
        }
      )

    fb =
      Enum.map_join(segs, "", fn seg ->
        t = val_str(seg["text"], s)

        case seg["kind"] do
          "del" -> "[-#{t}-]"
          "add" -> "[+#{t}+]"
          _ -> t
        end
      end)

    {:ok, emit(acc, blocks, fb)}
  end

  defp render_type("link", n, s, acc) do
    {l, d} = {val_str(n["label"], s), val_str(n["detail"], s)}

    with :ok <- safe_url(n["href"]),
         {:ok, link_md} <- format_mrkdwn_link(n["href"], l) do
      combined = "#{link_md} — #{esc(d)}"

      blocks =
        cond do
          d == "" -> [section_block(link_md)]
          cp_len(combined) <= @section_limit -> [section_block(combined)]
          true -> [section_block(link_md) | sections(esc(d))]
        end

      {:ok, emit(acc, blocks, join(["#{l} (#{n["href"]})", d], " — "))}
    end
  end

  defp render_type("button", %{"action" => %{"openUrl" => url}} = n, s, acc) do
    l = val_str(n["label"], s)

    with :ok <- safe_url(url),
         {:ok, mrk} <- format_mrkdwn_link(url, l, bold?: n["variant"] == "primary") do
      {:ok, emit(acc, [{:open_url_link, mrk}], "#{l} (#{url})")}
    end
  end

  defp render_type("button", %{"action" => %{"request" => _}}, _, _), do: {:error, @request_error}

  # Slack shows the whole view already and has no Home widget silent refresh target.
  defp render_type("button", %{"action" => %{"expand" => _}}, _, acc), do: {:ok, acc}
  defp render_type("button", %{"action" => %{"refresh" => _}}, _, acc), do: {:ok, acc}
  defp render_type("button", n, s, acc), do: {:ok, emit(acc, [], "[#{val_str(n["label"], s)}]")}

  defp render_type("tabs", n, s, acc) do
    Enum.reduce_while(n["items"] || [], {:ok, acc}, fn it, {:ok, cur} ->
      b = val_str(it["badge"], s)
      h = join([val_str(it["label"], s), if(b != "", do: "[#{b}]")], " ")

      case render_all(it["body"], s, emit(cur, bold_sections(h), h)) do
        {:ok, next} -> {:cont, {:ok, next}}
        err -> {:halt, err}
      end
    end)
  end

  defp render_type("range_bar", n, s, acc) do
    {label, bounds} = {val_str(n["label"], s), "#{val_str(n["min"], s)}–#{val_str(n["max"], s)}"}

    rows =
      Enum.map(
        n["ranges"] || [],
        &join(
          [val_str(&1["label"], s), "#{val_str(&1["start"], s)}–#{val_str(&1["end"], s)}"],
          ": "
        )
      )

    head = if label != "", do: "*#{esc(label)}* (#{esc(bounds)})", else: "*#{esc(bounds)}*"
    prefix = if label != "", do: "#{label} (#{bounds})", else: bounds

    {:ok,
     emit(
       acc,
       sections(Enum.join([head | Enum.map(rows, &"• #{esc(&1)}")], "\n")),
       "#{prefix}: #{Enum.join(rows, "; ")}"
     )}
  end

  defp render_type(kind, n, s, acc) when kind in ["toggle", "slider", "stepper", "segmented"] do
    v = if is_map(s), do: Map.get(s, n["bind"])

    l =
      case val_str(n["label"], s) do
        "" -> n["bind"]
        lbl -> lbl
      end

    fb =
      case kind do
        "toggle" ->
          if is_nil(v), do: l, else: "#{l}: #{format_scalar(v)}"

        "segmented" ->
          opts = Enum.map_join(n["options"] || [], " / ", &val_str(&1["label"], s))
          "#{l}: #{if v in [nil, ""], do: opts, else: format_scalar(v)}"

        _ ->
          u = val_str(n["unit"], s)

          if is_nil(v),
            do: "#{l} (#{figure_words("#{val_str(n["min"], s)}–#{val_str(n["max"], s)}", u, s)})",
            else: "#{l}: #{figure_words(v, u, s)}"
      end

    {:ok, emit(acc, [], fb)}
  end

  defp render_type("svg", n, s, acc) do
    aria =
      case val_str(n["ariaLabel"], s) do
        "" -> "Diagram"
        a -> a
      end

    texts =
      for %{"type" => "text", "text" => t} <- n["shapes"] || [], is_binary(t), do: val_str(t, s)

    {:ok, emit(acc, [], [aria | texts] |> Enum.uniq() |> Enum.join(" — "))}
  end

  defp list_item_title(%{"openUrl" => url}, title) do
    with :ok <- safe_url(url), do: format_mrkdwn_link(url, title, bold?: true)
  end

  defp list_item_title(_, title), do: {:ok, "*#{esc(title)}*"}

  defp render_table_data(cols, rows, align, title, acc) do
    cols = Enum.map(cols, &normalize_cell_text/1)
    rows = Enum.map(rows, fn r -> Enum.map(r, fn {t, m} -> {normalize_cell_text(t), m} end) end)

    chars =
      Enum.sum(Enum.map(cols, &cp_len/1)) + Enum.sum(for r <- rows, {t, _} <- r, do: cp_len(t))

    fb =
      join(
        [
          title,
          Enum.join(
            [
              Enum.join(cols, " | ")
              | Enum.map(rows, fn r -> Enum.map_join(r, " | ", &elem(&1, 0)) end)
            ],
            "\n"
          )
        ],
        "\n"
      )

    lead = if title && title != "", do: bold_sections(title), else: []

    if not acc.table? and chars <= @table_char_limit and length(rows) + 1 <= 100 and
         length(cols) in 1..20 do
      block = %{
        "type" => "table",
        "column_settings" =>
          Enum.with_index(cols, fn _, i ->
            %{"align" => Enum.at(align, i, "left"), "is_wrapped" => true}
          end),
        "rows" => [
          Enum.map(cols, &rich_cell(&1, true, false))
          | Enum.map(rows, fn r -> Enum.map(r, fn {t, m} -> rich_cell(t, false, m) end) end)
        ]
      }

      emit(%{acc | table?: true}, lead ++ [block], fb)
    else
      lines = [
        "*#{Enum.map_join(cols, " | ", &esc/1)}*"
        | Enum.map(rows, fn r ->
            Enum.map_join(r, " | ", fn {t, m} -> if(m, do: "`#{code_esc(t)}`", else: esc(t)) end)
          end)
      ]

      emit(acc, lead ++ sections(Enum.join(lines, "\n")), fb)
    end
  end

  defp coalesce(items) do
    items
    |> Enum.chunk_by(fn
      {tag, _} when tag in [:metric_field, :badge, :open_url_link] -> tag
      _ -> make_ref()
    end)
    |> Enum.flat_map(fn
      [{:metric_field, _} | _] = g ->
        g
        |> Enum.map(&elem(&1, 1))
        |> Enum.chunk_every(@max_fields)
        |> Enum.map(&%{"type" => "section", "fields" => &1})

      [{:badge, _} | _] = g ->
        chunk_blocks(
          Enum.map_join(g, "  ", fn {:badge, b} -> "`#{code_esc(b)}`" end),
          @context_limit,
          &context_block/1
        )

      [{:open_url_link, _} | _] = g ->
        pack_atomic_links(Enum.map(g, &elem(&1, 1)), "  ·  ")

      [b] ->
        [b]
    end)
  end

  defp pack_atomic_links(links, sep) do
    sep_len = cp_len(sep)

    {groups_rev, cur_rev, _} =
      Enum.reduce(links, {[], [], 0}, fn link, {groups, cur, used} ->
        len = cp_len(link)

        cond do
          cur == [] -> {groups, [link], len}
          used + sep_len + len <= @section_limit -> {groups, [link | cur], used + sep_len + len}
          true -> {[Enum.reverse(cur) | groups], [link], len}
        end
      end)

    groups_rev
    |> then(&if(cur_rev == [], do: &1, else: [Enum.reverse(cur_rev) | &1]))
    |> Enum.reverse()
    |> Enum.map(&section_block(Enum.join(&1, sep)))
  end

  defp format_mrkdwn_link(url, label, opts \\ []) do
    bold? = Keyword.get(opts, :bold?, false)
    avail = @section_limit - cp_len(url) - 3 - if(bold?, do: 2, else: 0)

    with true <- avail >= 1,
         label_text = if(String.trim(label) == "", do: url, else: label),
         escaped when escaped != "" <- esc_slice_cp(label_text, avail, allow_ellipsis?: false) do
      link = "<#{url}|#{escaped}>"
      {:ok, if(bold?, do: "*#{link}*", else: link)}
    else
      _ -> {:error, @link_limit_error}
    end
  end

  defp build_fallback(lines_rev) do
    raw =
      lines_rev
      |> Enum.reverse()
      |> Enum.reduce_while({[], 0}, fn line, {acc, bytes} ->
        t = String.trim(line)

        cond do
          t == "" -> {:cont, {acc, bytes}}
          bytes > @fallback_limit * 4 -> {:halt, {acc, bytes}}
          true -> {:cont, {[t | acc], bytes + byte_size(t) + 1}}
        end
      end)
      |> elem(0)
      |> Enum.reverse()
      |> Enum.join("\n")

    esc_slice_cp(if(raw == "", do: "Structured view", else: raw), @fallback_limit)
  end

  defp title_blocks(t),
    do:
      if(cp_len(t) <= @header_limit,
        do: [%{"type" => "header", "text" => plain_text(t, @header_limit)}],
        else: bold_sections(t)
      )

  defp bold_sections(t), do: chunk_blocks(esc(t), @section_limit - 2, &section_block("*#{&1}*"))
  defp sections(t), do: chunk_blocks(t, @section_limit, &section_block/1)
  defp context_blocks(""), do: []
  defp context_blocks(t), do: chunk_blocks(esc(t), @context_limit, &context_block/1)

  defp mono_sections(t) do
    if String.contains?(t, "\n"),
      do:
        t
        |> String.replace("```", "'''")
        |> chunk_blocks(@section_limit - 8, &section_block("```\n#{&1}\n```")),
      else: t |> code_esc() |> chunk_blocks(@section_limit - 2, &section_block("`#{&1}`"))
  end

  defp section_block(t), do: %{"type" => "section", "text" => mrkdwn(t, @section_limit)}
  defp chunk_blocks(t, limit, fun), do: t |> chunk_text(limit) |> Enum.map(fun)
  defp context_block(t), do: %{"type" => "context", "elements" => [mrkdwn(t, @context_limit)]}

  defp plain_text(t, max) do
    s = t |> to_string() |> String.trim()

    %{
      "type" => "plain_text",
      "text" => if(s == "", do: "—", else: slice_cp(s, max)),
      "emoji" => true
    }
  end

  defp mrkdwn(t, max),
    do: %{
      "type" => "mrkdwn",
      "text" => if(t == "", do: "—", else: slice_cp(t, max)),
      "verbatim" => true
    }

  defp safe_url(url) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: "https", host: h, userinfo: nil}} when is_binary(h) and h != "" ->
        if cp_len(url) <= @url_limit,
          do: :ok,
          else: {:error, "URL exceeds Slack's #{@url_limit}-character limit"}

      _ ->
        {:error, @url_error}
    end
  end

  defp safe_url(_), do: {:error, @url_error}

  defp table_cell(%{"text" => t} = c, s) do
    b = val_str(c["badge"], s)

    {normalize_cell_text(join([val_str(t, s), if(b != "", do: "[#{b}]")], " ")),
     c["mono"] == true}
  end

  defp table_cell(v, s), do: {normalize_cell_text(val_str(v, s)), false}
  defp normalize_cell_text(t), do: if(String.trim(t) == "", do: "—", else: t)

  defp rich_cell(t, bold?, mono?) do
    style =
      Map.merge(
        if(bold?, do: %{"bold" => true}, else: %{}),
        if(mono?, do: %{"code" => true}, else: %{})
      )

    el =
      maybe_put(
        %{"type" => "text", "text" => normalize_cell_text(t)},
        "style",
        if(map_size(style) > 0, do: style)
      )

    %{"type" => "rich_text", "elements" => [%{"type" => "rich_text_section", "elements" => [el]}]}
  end

  defp chunk_rich(elems, max) do
    {chunks, cur, _} =
      Enum.reduce(elems, {[], [], 0}, fn el, {cs, cur, len} ->
        n = cp_len(el["text"])

        if cur != [] and len + n > max,
          do: {[Enum.reverse(cur) | cs], [el], n},
          else: {cs, [el | cur], len + n}
      end)

    Enum.reverse(if cur == [], do: chunks, else: [Enum.reverse(cur) | chunks])
  end

  defp chunk_text("", _limit), do: []

  defp chunk_text(text, limit) when is_binary(text) and limit > 0 do
    cond do
      byte_size(text) <= limit -> [text]
      ascii_no_cr?(text) -> chunk_ascii(text, 0, byte_size(text), limit, [])
      true -> chunk_graphemes(text, limit, {[], 0, nil, false}, [])
    end
  end

  defp chunk_ascii(_text, offset, total, _limit, acc) when offset >= total, do: Enum.reverse(acc)

  defp chunk_ascii(text, offset, total, limit, acc) do
    if total - offset <= limit do
      Enum.reverse([binary_part(text, offset, total - offset) | acc])
    else
      split_len =
        case find_last_nl(text, offset, offset + limit - 1) do
          pos when is_integer(pos) and pos > offset -> pos - offset
          _ -> limit
        end

      next = skip_nls(text, offset + split_len, total)
      chunk_ascii(text, next, total, limit, [binary_part(text, offset, split_len) | acc])
    end
  end

  defp find_last_nl(_text, start, idx) when idx < start, do: nil

  defp find_last_nl(text, start, idx),
    do: if(:binary.at(text, idx) == ?\n, do: idx, else: find_last_nl(text, start, idx - 1))

  defp skip_nls(text, idx, total) when idx < total,
    do: if(:binary.at(text, idx) == ?\n, do: skip_nls(text, idx + 1, total), else: idx)

  defp skip_nls(_text, idx, _total), do: idx

  defp ascii_no_cr?(<<>>), do: true
  defp ascii_no_cr?(<<b, rest::binary>>) when b < 128 and b != ?\r, do: ascii_no_cr?(rest)
  defp ascii_no_cr?(_), do: false

  defp chunk_graphemes("", _limit, {cur, _, _, _}, out),
    do: Enum.reverse(if cur == [], do: out, else: [rev_bin(cur) | out])

  defp chunk_graphemes("\n" <> rest, limit, {[], 0, nil, true}, out),
    do: chunk_graphemes(rest, limit, {[], 0, nil, true}, out)

  defp chunk_graphemes(bin, limit, {cur, len, nl, _}, out) do
    {g, rest} = String.next_grapheme(bin)
    c_raw = cp_len(g)
    {g, c} = if c_raw > limit, do: {"…", 1}, else: {g, c_raw}

    cond do
      len + c <= limit ->
        next_nl =
          cond do
            g == "\n" and cur != [] -> {cur, [], 0}
            is_tuple(nl) -> {elem(nl, 0), [g | elem(nl, 1)], elem(nl, 2) + c}
            true -> nil
          end

        chunk_graphemes(rest, limit, {[g | cur], len + c, next_nl, false}, out)

      is_tuple(nl) ->
        {before_nl, after_nl, after_len} = nl
        out = [rev_bin(before_nl) | out]

        cond do
          after_nl == [] and g == "\n" ->
            chunk_graphemes(rest, limit, {[], 0, nil, true}, out)

          after_len + c <= limit ->
            next_nl = if g == "\n" and after_nl != [], do: {after_nl, [], 0}, else: nil
            chunk_graphemes(rest, limit, {[g | after_nl], after_len + c, next_nl, false}, out)

          true ->
            restart_chunk(rest, limit, g, c, [rev_bin(after_nl) | out])
        end

      true ->
        restart_chunk(rest, limit, g, c, [rev_bin(cur) | out])
    end
  end

  defp restart_chunk(rest, limit, "\n", _c, out),
    do: chunk_graphemes(rest, limit, {[], 0, nil, true}, out)

  defp restart_chunk(rest, limit, g, c, out),
    do: chunk_graphemes(rest, limit, {[g], c, nil, false}, out)

  defp cp_len(<<b>>) when b < 128, do: 1
  defp cp_len(s) when is_binary(s), do: for(<<_::utf8 <- s>>, reduce: 0, do: (n -> n + 1))

  defp slice_cp(s, max) when is_binary(s) and is_integer(max) do
    cond do
      max <= 0 -> ""
      byte_size(s) <= max -> s
      true -> take_cp(s, max, false, true, [], 0)
    end
  end

  defp esc_slice_cp(raw, max, opts \\ []) when is_binary(raw) and is_integer(max) do
    if max <= 0,
      do: "",
      else: take_cp(raw, max, true, Keyword.get(opts, :allow_ellipsis?, true), [], 0)
  end

  defp take_cp("", _max, _esc?, _ellipsis?, acc, _used), do: rev_bin(acc)

  defp take_cp(bin, max, esc?, ellipsis?, acc, used) do
    {g, rest} = String.next_grapheme(bin)
    out = if esc?, do: esc(g), else: g
    c = cp_len(out)

    cond do
      used + c <= max -> take_cp(rest, max, esc?, ellipsis?, [out | acc], used + c)
      acc == [] and ellipsis? -> "…"
      true -> rev_bin(acc)
    end
  end

  # A Slack message is drawn as a chat message is.
  defp visible?(%{"when" => expr}, state) when is_binary(expr) do
    case DynamicUIView.size_match(expr, "chat") do
      nil -> state_visible?(expr, state)
      shown -> shown
    end
  end

  defp visible?(_, _), do: true

  defp state_visible?(expr, state) do
    {s, t} = {if(is_map(state), do: state, else: %{}), String.trim(expr)}

    cond do
      t == "" or cp_len(t) > 80 ->
        true

      match?({idx, 2} when idx > 0, :binary.match(t, "!=")) ->
        [k, v] = String.split(t, "!=", parts: 2)
        key = String.trim(k)
        valid_state_key?(key) and format_scalar(Map.get(s, key)) != String.trim(v)

      match?({idx, 1} when idx > 0, :binary.match(t, "=")) ->
        [k, v] = String.split(t, "=", parts: 2)
        key = String.trim(k)
        valid_state_key?(key) and format_scalar(Map.get(s, key)) == String.trim(v)

      String.starts_with?(t, "!") ->
        key = t |> String.slice(1..-1//1) |> String.trim()
        valid_state_key?(key) and not truthy_scalar?(Map.get(s, key))

      true ->
        valid_state_key?(t) and truthy_scalar?(Map.get(s, t))
    end
  end

  defp truthy_scalar?(v) when is_boolean(v), do: v
  defp truthy_scalar?(v) when is_number(v), do: match?({:ok, f} when f != 0.0, to_finite_float(v))
  defp truthy_scalar?(v) when is_binary(v), do: String.trim(v) != ""
  defp truthy_scalar?(_), do: false

  defp to_finite_float(v) when is_float(v), do: {:ok, v}

  defp to_finite_float(v) when is_integer(v) do
    {:ok, v * 1.0}
  rescue
    ArithmeticError -> :error
  end

  defp to_finite_float(_), do: :error

  defp valid_state_key?(key) when is_binary(key), do: Regex.match?(@state_key_regex, key)
  defp valid_state_key?(_), do: false

  defp format_scalar(nil), do: ""
  defp format_scalar(v) when is_boolean(v), do: Atom.to_string(v)
  defp format_scalar(v) when is_number(v), do: format_number(v)
  defp format_scalar(v) when is_binary(v), do: v
  defp format_scalar(_), do: ""

  defp format_number(v) do
    with {:ok, f} when f != 0.0 <- to_finite_float(v),
         cleaned when cleaned != 0.0 <-
           (try do
              abs(f)
              |> then(&:io_lib.format(~c"~.12e", [&1]))
              |> IO.iodata_to_binary()
              |> String.to_float()
            rescue
              ArgumentError -> 0.0
            end) do
      {digits, exp} = cleaned |> :erlang.float_to_binary([:short]) |> parse_short_decimal()
      body = format_ecma_decimal(digits, exp)
      if body == "0", do: "0", else: if(f < 0, do: "-" <> body, else: body)
    else
      _ -> "0"
    end
  end

  defp parse_short_decimal(str) do
    {mant, base_exp} =
      case String.split(str, "e", parts: 2) do
        [m, e] -> {m, String.to_integer(e)}
        [m] -> {m, 0}
      end

    {int_part, frac_part} =
      case String.split(mant, ".", parts: 2) do
        [i, f] -> {i, f}
        [i] -> {i, ""}
      end

    case String.trim_leading(int_part, "0") do
      "" ->
        case String.trim_leading(frac_part, "0") do
          "" ->
            {"0", 0}

          ft ->
            {String.trim_trailing(ft, "0"), base_exp - (byte_size(frac_part) - byte_size(ft)) - 1}
        end

      it ->
        {String.trim_trailing(it <> frac_part, "0"), base_exp + byte_size(it) - 1}
    end
  end

  defp format_ecma_decimal("0", _exp), do: "0"

  defp format_ecma_decimal(digits, exp) do
    {k, n} = {byte_size(digits), exp + 1}

    cond do
      k <= n and n <= 21 ->
        digits <> String.duplicate("0", n - k)

      0 < n and n <= 21 ->
        binary_part(digits, 0, n) <> "." <> binary_part(digits, n, k - n)

      -6 < n and n <= 0 ->
        "0." <> String.duplicate("0", -n) <> digits

      true ->
        mant =
          if k == 1,
            do: digits,
            else: binary_part(digits, 0, 1) <> "." <> binary_part(digits, 1, k - 1)

        mant <> "e" <> if(exp >= 0, do: "+", else: "-") <> Integer.to_string(abs(exp))
    end
  end

  defp val_str(nil, _), do: ""
  defp val_str(v, s) when is_binary(v), do: interpolate_template(v, s)
  defp val_str(v, _), do: format_scalar(v)

  defp interpolate_template(str, state) do
    if String.contains?(str, "{") or String.contains?(str, "}"),
      do: scan_template(str, if(is_map(state), do: state, else: %{}), []),
      else: str
  end

  defp scan_template("", _state, acc), do: rev_bin(acc)
  defp scan_template("{{" <> rest, state, acc), do: scan_template(rest, state, ["{" | acc])
  defp scan_template("}}" <> rest, state, acc), do: scan_template(rest, state, ["}" | acc])

  defp scan_template("{" <> rest, state, acc) do
    case :binary.match(rest, "}") do
      {idx, 1} when idx > 0 ->
        key = rest |> binary_part(0, idx) |> String.trim()
        after_brace = binary_part(rest, idx + 1, byte_size(rest) - idx - 1)

        if valid_state_key?(key) and Map.has_key?(state, key),
          do: scan_template(after_brace, state, [format_scalar(state[key]) | acc]),
          else: scan_template(rest, state, ["{" | acc])

      _ ->
        scan_template(rest, state, ["{" | acc])
    end
  end

  defp scan_template(<<ch::utf8, rest::binary>>, state, acc),
    do: scan_template(rest, state, [<<ch::utf8>> | acc])

  defp rev_bin(acc), do: acc |> Enum.reverse() |> IO.iodata_to_binary()

  defp with_status(status, label), do: join([@status_marks[status], label], " ")
  defp names(people, s), do: people |> List.wrap() |> Enum.map_join(", ", &val_str(&1, s))

  # A figure as every client sets it (viewDraw.ts `figureWords`): thousands apart, a
  # currency's sign before the digits. Words with no digit take no sign, and a sign
  # already there is not set twice.
  defp figure_words(value, unit, s) do
    sign = String.trim(unit)
    currency? = Regex.match?(~r/^(?:[A-Z]{1,3})?[$€£¥₩₹]$/u, sign)
    said = if groups?(value, unit, currency?), do: group(value), else: val_str(value, s)
    figure? = Regex.match?(~r/\d/, said)

    cond do
      unit == "" ->
        said

      sign == "%" ->
        if figure? and not Regex.match?(~r/%\s*$/, said), do: said <> "%", else: said

      currency? ->
        if figure? and not Regex.match?(~r/[$€£¥₩₹]/u, said),
          do: String.replace(said, ~r/^\D*/u, &(&1 <> sign), global: false),
          else: said

      String.starts_with?(unit, ["%", "°"]) ->
        said <> unit

      true ->
        said <> " " <> unit
    end
  end

  # A short figure of no unit may be a year.
  defp groups?(value, unit, currency?) when is_number(value),
    do: currency? or abs(value) >= 10_000 or (abs(value) >= 1000 and unit not in ["", "年"])

  defp groups?(_, _, _), do: false

  defp group(value) do
    text = format_scalar(value)

    case Regex.run(~r/^(-?\d+)(\.\d+)?$/, text) do
      [_, whole | rest] -> Regex.replace(~r/\B(?=(\d{3})+$)/, whole, ",") <> Enum.join(rest)
      _ -> text
    end
  end

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)
  defp join(parts, sep), do: parts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(sep)

  defp esc(v),
    do:
      v
      |> to_string()
      |> String.replace("&", "&amp;")
      |> String.replace("<", "&lt;")
      |> String.replace(">", "&gt;")

  defp code_esc(v), do: v |> to_string() |> String.replace("`", "'")

  defp emit(acc, blocks, fb) do
    acc = if blocks == [], do: acc, else: %{acc | blocks: Enum.reverse(blocks) ++ acc.blocks}
    if is_binary(fb) and fb != "", do: %{acc | fallback: [fb | acc.fallback]}, else: acc
  end
end
