defmodule SalixVerifiedKernel.Terminal do
  @moduledoc """
  A VT100 terminal emulator with common xterm extensions, implemented in pure
  Elixir for `ssh.screen` (`SalixAgent.SSH.Session`).

  Supports C0 controls, ESC sequences (DECSC/DECRC, IND, NEL, RI, HTS, RIS,
  DECALN, G0/G1 DEC Special Graphics), CSI sequences (cursor motion, erase,
  insert/delete, scroll regions, tabs, IRM, DECSET/DECRST including alternate
  screen 47/1047/1048/1049 and DECCKM, DSR/DA replies, SGR ignored), OSC 0/2
  window titles, UTF-8 split across `feed/2` chunks, East Asian wide characters,
  and combining marks.

  ## Resource bounds

  - Grid size is clamped to `<= 500x200` (`10..500` cols by `2..200` rows).
  - CSI parameters are capped at `<= 192` bytes, `<= 32` parameters, and
    `<= 65535` per parameter value.
  - CSI intermediate bytes are tracked as a boolean flag (`has_inter`) rather
    than accumulated in a buffer.
  - OSC payloads are capped at `<= 4096` bytes.
  - Combining characters are capped at `<= 64` bytes per cell (tightened from
    the previous whole-screen 4096-character budget to 64 bytes per cell).
  """

  import Bitwise

  @max_param_bytes 192
  @max_params 32
  @max_param 65_535
  @max_osc_bytes 4096
  @max_cell_bytes 64
  @replacement "\uFFFD"

  defstruct [
    :grid,
    :cols,
    :rows,
    :bottom,
    :tabs,
    top: 0,
    x: 0,
    y: 0,
    pending_wrap: false,
    last_char: nil,
    origin: false,
    autowrap: true,
    insert: false,
    cursor_visible: true,
    app_cursor: false,
    g0: false,
    g1: false,
    shift1: false,
    saved: nil,
    alt: nil,
    title: "",
    replies: [],
    parser: :ground,
    utf8_cp: 0,
    utf8_need: 0,
    utf8_seen: 0
  ]

  @opaque t :: %__MODULE__{}

  @doc "Clamp a requested size to the supported bounds."
  @spec clamp_size(integer(), integer()) :: {pos_integer(), pos_integer()}
  def clamp_size(cols, rows), do: {cols |> max(10) |> min(500), rows |> max(2) |> min(200)}

  @doc "A blank terminal of `cols` × `rows`."
  @spec new(integer(), integer()) :: t()
  def new(cols \\ 80, rows \\ 24) do
    {cols, rows} = clamp_size(cols, rows)

    %__MODULE__{
      grid: fresh_grid(rows),
      cols: cols,
      rows: rows,
      bottom: rows - 1,
      tabs: default_tabs(cols)
    }
  end

  @doc """
  Process output bytes from the remote side. Returns the updated terminal and
  any replies it owes the remote side, such as a cursor position report.
  """
  @spec feed(t(), binary()) :: {t(), binary()}
  def feed(%__MODULE__{} = term, data) when is_binary(data) do
    term = feed_bytes(term, data)
    replies = term.replies |> Enum.reverse() |> IO.iodata_to_binary()
    {%{term | replies: []}, replies}
  end

  @doc """
  Change the screen size. Content keeps its top-left position; when the
  cursor would fall below the new last row, the top rows scroll off.
  """
  @spec resize(t(), integer(), integer()) :: t()
  def resize(%__MODULE__{} = term, cols, rows) do
    {cols, rows} = clamp_size(cols, rows)
    drop = max(term.y - (rows - 1), 0)
    alt = if term.alt, do: resize_grid(term.alt, cols, rows, drop), else: nil

    %{
      term
      | grid: resize_grid(term.grid, cols, rows, drop),
        alt: alt,
        cols: cols,
        rows: rows,
        top: 0,
        bottom: rows - 1,
        x: min(term.x, cols - 1),
        y: min(term.y - drop, rows - 1),
        pending_wrap: false,
        tabs: default_tabs(cols)
    }
  end

  @doc """
  The visible screen: one string per row (trailing blanks removed), the
  1-based cursor position and visibility, the title, and whether the
  alternate screen (used by full-screen programs) is active.
  """
  @spec snapshot(t()) :: map()
  def snapshot(%__MODULE__{} = term) do
    lines =
      for y <- 0..(term.rows - 1) do
        render_row(elem(term.grid, y))
      end

    %{
      "cols" => term.cols,
      "rows" => term.rows,
      "lines" => lines,
      "cursor" => %{
        "row" => term.y + 1,
        "col" => term.x + 1,
        "visible" => term.cursor_visible
      },
      "title" => term.title,
      "alternate_screen" => not is_nil(term.alt)
    }
  end

  @doc "Whether the remote side selected application cursor keys (DECCKM)."
  @spec application_cursor?(t()) :: boolean()
  def application_cursor?(%__MODULE__{app_cursor: app_cursor}), do: app_cursor

  # ---- byte loop -------------------------------------------------------------

  defp feed_bytes(term, <<>>), do: term

  defp feed_bytes(%__MODULE__{utf8_need: 0, parser: :ground} = term, <<c, rest::binary>>)
       when c >= 0x20 and c < 0x7F do
    {run, tail} = take_printable_ascii(rest, <<c>>)
    term |> write_ascii(run) |> feed_bytes(tail)
  end

  defp feed_bytes(term, <<c, rest::binary>>) do
    term |> step(c) |> feed_bytes(rest)
  end

  defp take_printable_ascii(<<c, rest::binary>>, acc) when c >= 0x20 and c < 0x7F,
    do: take_printable_ascii(rest, <<acc::binary, c>>)

  defp take_printable_ascii(rest, acc), do: {acc, rest}

  defp step(%__MODULE__{utf8_need: 0} = term, c), do: non_utf8_byte(term, c)

  defp step(%__MODULE__{utf8_need: need, utf8_seen: seen, utf8_cp: cp} = term, c)
       when (c &&& 0xC0) == 0x80 do
    cp = cp <<< 6 ||| (c &&& 0x3F)
    seen = seen + 1

    if seen < need do
      %{term | utf8_cp: cp, utf8_seen: seen}
    else
      length = need + 1
      term = %{term | utf8_cp: 0, utf8_need: 0, utf8_seen: 0}

      if valid_codepoint?(cp, length),
        do: print_codepoint(term, cp),
        else: invalid_utf8(term, length)
    end
  end

  defp step(%__MODULE__{utf8_seen: seen} = term, c) do
    term |> invalid_utf8(seen + 1) |> non_utf8_byte(c)
  end

  defp valid_codepoint?(cp, length) do
    minimum =
      case length do
        2 -> 0x80
        3 -> 0x800
        _ -> 0x10000
      end

    cp >= minimum and cp <= 0x10FFFF and not (cp >= 0xD800 and cp <= 0xDFFF)
  end

  defp invalid_utf8(term, count) do
    term = %{term | utf8_need: 0, utf8_seen: 0, utf8_cp: 0}
    Enum.reduce(1..count//1, term, fn _, acc -> put_char(acc, @replacement, 1) end)
  end

  defp non_utf8_byte(%__MODULE__{parser: parser} = term, c)
       when c in [0x18, 0x1A] and parser != :ground do
    %{term | parser: :ground}
  end

  defp non_utf8_byte(%__MODULE__{parser: parser} = term, 0x1B)
       when not (is_tuple(parser) and elem(parser, 0) in [:osc, :str]) do
    %{term | parser: :escape}
  end

  defp non_utf8_byte(%__MODULE__{parser: :ground} = term, c), do: ground_byte(term, c)
  defp non_utf8_byte(%__MODULE__{parser: :escape} = term, c), do: escape_byte(term, c)

  defp non_utf8_byte(%__MODULE__{parser: {:esc_int, slot}} = term, c),
    do: escape_intermediate(term, slot, c)

  defp non_utf8_byte(%__MODULE__{parser: {:csi, priv, params, has_inter}} = term, c),
    do: csi_byte(%{term | parser: :ground}, priv, params, has_inter, c)

  defp non_utf8_byte(%__MODULE__{parser: {:osc, acc, esc}} = term, c),
    do: osc_byte(%{term | parser: :ground}, acc, esc, c)

  defp non_utf8_byte(%__MODULE__{parser: {:str, esc}} = term, c) do
    parser =
      cond do
        esc and c == 0x5C -> :ground
        c == 0x1B -> {:str, true}
        true -> {:str, false}
      end

    %{term | parser: parser}
  end

  defp ground_byte(term, c) when c < 0x20, do: control(term, c)
  defp ground_byte(term, c) when c < 0x7F, do: print_codepoint(term, c)
  defp ground_byte(term, 0x7F), do: term

  defp ground_byte(term, c) when c >= 0xC2 and c <= 0xDF,
    do: %{term | utf8_cp: c &&& 0x1F, utf8_need: 1, utf8_seen: 0}

  defp ground_byte(term, c) when c >= 0xE0 and c <= 0xEF,
    do: %{term | utf8_cp: c &&& 0x0F, utf8_need: 2, utf8_seen: 0}

  defp ground_byte(term, c) when c >= 0xF0 and c <= 0xF4,
    do: %{term | utf8_cp: c &&& 0x07, utf8_need: 3, utf8_seen: 0}

  defp ground_byte(term, _c), do: put_char(term, @replacement, 1)

  # ---- controls and escape sequences -----------------------------------------

  defp control(term, 0x08), do: %{term | x: max(term.x - 1, 0), pending_wrap: false}
  defp control(term, 0x09), do: tab_forward(term, 1)
  defp control(term, c) when c in [0x0A, 0x0B, 0x0C], do: index(term)
  defp control(term, 0x0D), do: %{term | x: 0, pending_wrap: false}
  defp control(term, 0x0E), do: %{term | shift1: true}
  defp control(term, 0x0F), do: %{term | shift1: false}
  defp control(term, _c), do: term

  defp escape_byte(term, c) when c < 0x20, do: %{control(term, c) | parser: :escape}
  defp escape_byte(term, 0x5B), do: %{term | parser: {:csi, 0, <<>>, false}}
  defp escape_byte(term, 0x5D), do: %{term | parser: {:osc, <<>>, false}}

  defp escape_byte(term, c) when c in [0x50, 0x58, 0x5E, 0x5F],
    do: %{term | parser: {:str, false}}

  defp escape_byte(term, 0x37), do: %{save_cursor(term) | parser: :ground}
  defp escape_byte(term, 0x38), do: %{restore_cursor(term) | parser: :ground}
  defp escape_byte(term, 0x44), do: %{index(term) | parser: :ground}
  defp escape_byte(term, 0x45), do: %{index(%{term | x: 0}) | parser: :ground}
  defp escape_byte(term, 0x4D), do: %{reverse_index(term) | parser: :ground}

  defp escape_byte(term, 0x48),
    do: %{term | parser: :ground, tabs: MapSet.put(term.tabs, term.x)}

  defp escape_byte(term, 0x63) do
    fresh = new(term.cols, term.rows)
    %{fresh | replies: term.replies}
  end

  defp escape_byte(term, c) when c <= 0x2F, do: %{term | parser: {:esc_int, c}}
  defp escape_byte(term, _c), do: %{term | parser: :ground}

  defp escape_intermediate(term, 0x28, c), do: %{term | parser: :ground, g0: c == 0x30}
  defp escape_intermediate(term, 0x29, c), do: %{term | parser: :ground, g1: c == 0x30}

  defp escape_intermediate(term, 0x23, 0x38) do
    row = Map.new(0..(term.cols - 1), &{&1, "E"})
    grid = List.duplicate(row, term.rows) |> List.to_tuple()
    %{term | parser: :ground, grid: grid, x: 0, y: 0, pending_wrap: false}
  end

  defp escape_intermediate(term, _slot, _c), do: %{term | parser: :ground}

  # ---- CSI -------------------------------------------------------------------

  defp csi_byte(term, priv, params, has_inter, c) when c < 0x20,
    do: %{control(term, c) | parser: {:csi, priv, params, has_inter}}

  defp csi_byte(term, 0, <<>>, false, c) when c in [0x3C, 0x3D, 0x3E, 0x3F],
    do: %{term | parser: {:csi, c, <<>>, false}}

  defp csi_byte(term, priv, params, has_inter, c)
       when (c >= 0x30 and c <= 0x39) or c in [0x3B, 0x3A] do
    params = if byte_size(params) < @max_param_bytes, do: <<params::binary, c>>, else: params
    %{term | parser: {:csi, priv, params, has_inter}}
  end

  defp csi_byte(term, priv, params, _has_inter, c) when c >= 0x20 and c <= 0x2F,
    do: %{term | parser: {:csi, priv, params, true}}

  defp csi_byte(term, priv, params, has_inter, c) when c >= 0x40 and c <= 0x7E,
    do: dispatch_csi(term, priv, parse_params(params), has_inter, c)

  defp csi_byte(term, priv, params, has_inter, _c),
    do: %{term | parser: {:csi, priv, params, has_inter}}

  defp parse_params(<<>>), do: [0]

  defp parse_params(bytes) do
    bytes
    |> parse_params_loop(0, [])
    |> Enum.reverse()
    |> Enum.take(@max_params)
  end

  defp parse_params_loop(<<>>, current, acc), do: [current | acc]

  defp parse_params_loop(<<c, rest::binary>>, current, acc) when c in [0x3B, 0x3A],
    do: parse_params_loop(rest, 0, [current | acc])

  defp parse_params_loop(<<c, rest::binary>>, current, acc),
    do: parse_params_loop(rest, min(@max_param, current * 10 + (c - 0x30)), acc)

  defp param(params, idx, default) do
    case Enum.at(params, idx, 0) do
      0 -> default
      v -> v
    end
  end

  defp count(params), do: param(params, 0, 1)

  defp dispatch_csi(term, _priv, _params, true, _final), do: term

  defp dispatch_csi(term, 0, params, false, final) do
    case final do
      0x40 ->
        insert_chars(term, count(params))

      0x41 ->
        cursor_up(term, count(params))

      0x42 ->
        cursor_down(term, count(params))

      0x43 ->
        move_to(term, term.x + count(params), term.y)

      0x44 ->
        move_to(term, max(term.x - count(params), 0), term.y)

      0x45 ->
        %{cursor_down(term, count(params)) | x: 0}

      0x46 ->
        %{cursor_up(term, count(params)) | x: 0}

      f when f in [0x47, 0x60] ->
        move_to(term, count(params) - 1, term.y)

      f when f in [0x48, 0x66] ->
        cursor_position(term, params)

      0x49 ->
        tab_forward(term, count(params))

      0x4A ->
        erase_display(term, param(params, 0, 0))

      0x4B ->
        erase_line(term, param(params, 0, 0))

      0x4C ->
        insert_lines(term, count(params))

      0x4D ->
        delete_lines(term, count(params))

      0x50 ->
        delete_chars(term, count(params))

      0x53 ->
        scroll_up(term, term.top, term.bottom, count(params))

      0x54 ->
        scroll_down(term, term.top, term.bottom, count(params))

      0x58 ->
        erase_chars(term, count(params))

      0x5A ->
        tab_backward(term, count(params))

      0x61 ->
        move_to(term, term.x + count(params), term.y)

      0x62 ->
        repeat_last(term, count(params))

      0x63 ->
        if param(params, 0, 0) == 0, do: reply(term, "\e[?1;2c"), else: term

      0x64 ->
        move_to(term, term.x, row_origin(term) + count(params) - 1)

      0x65 ->
        move_to(term, term.x, term.y + count(params))

      0x67 ->
        clear_tabs(term, param(params, 0, 0))

      0x68 ->
        Enum.reduce(params, term, fn p, t -> if p == 4, do: %{t | insert: true}, else: t end)

      0x6C ->
        Enum.reduce(params, term, fn p, t -> if p == 4, do: %{t | insert: false}, else: t end)

      0x6E ->
        device_status(term, param(params, 0, 0), "")

      0x72 ->
        set_scroll_region(term, params)

      0x73 ->
        save_cursor(term)

      0x75 ->
        restore_cursor(term)

      _ ->
        term
    end
  end

  defp dispatch_csi(term, 0x3F, params, false, final) do
    case final do
      0x68 -> Enum.reduce(params, term, &set_private_mode(&2, &1, true))
      0x6C -> Enum.reduce(params, term, &set_private_mode(&2, &1, false))
      0x6E -> device_status(term, param(params, 0, 0), "?")
      _ -> term
    end
  end

  defp dispatch_csi(term, 0x3E, params, false, 0x63) do
    if param(params, 0, 0) == 0, do: reply(term, "\e[>0;0;0c"), else: term
  end

  defp dispatch_csi(term, _priv, _params, _has_inter, _final), do: term

  defp set_private_mode(term, 1, on), do: %{term | app_cursor: on}
  defp set_private_mode(term, 6, on), do: home(%{term | origin: on})
  defp set_private_mode(term, 7, on), do: %{term | autowrap: on, pending_wrap: false}
  defp set_private_mode(term, 25, on), do: %{term | cursor_visible: on}
  defp set_private_mode(term, mode, on) when mode in [47, 1047], do: alternate_screen(term, on)
  defp set_private_mode(term, 1048, true), do: save_cursor(term)
  defp set_private_mode(term, 1048, false), do: restore_cursor(term)

  defp set_private_mode(term, 1049, true),
    do: term |> save_cursor() |> alternate_screen(true)

  defp set_private_mode(term, 1049, false),
    do: term |> alternate_screen(false) |> restore_cursor()

  defp set_private_mode(term, _mode, _on), do: term

  defp device_status(term, 5, marker), do: reply(term, "\e[#{marker}0n")

  defp device_status(term, 6, marker) do
    reply(term, "\e[#{marker}#{max(term.y - row_origin(term), 0) + 1};#{term.x + 1}R")
  end

  defp device_status(term, _code, _marker), do: term

  defp reply(term, text), do: %{term | replies: [text | term.replies]}

  # ---- OSC -------------------------------------------------------------------

  defp osc_byte(term, acc, esc, c) when c == 0x07 or (esc and c == 0x5C),
    do: osc_dispatch(term, acc)

  defp osc_byte(term, acc, _esc, 0x1B),
    do: %{term | parser: {:osc, acc, true}}

  defp osc_byte(term, acc, _esc, c) do
    acc = if byte_size(acc) < @max_osc_bytes, do: <<acc::binary, c>>, else: acc
    %{term | parser: {:osc, acc, false}}
  end

  defp osc_dispatch(term, <<code>>) when code in [?0, ?2], do: %{term | title: ""}

  defp osc_dispatch(term, <<code, ?;, rest::binary>>) when code in [?0, ?2],
    do: %{term | title: sanitize_utf8(rest)}

  defp osc_dispatch(term, _acc), do: term

  defp sanitize_utf8(bytes) do
    if String.valid?(bytes) do
      bytes
    else
      for <<b <- bytes>>, into: "" do
        if b < 0x80, do: <<b>>, else: @replacement
      end
    end
  end

  # ---- cursor and tabs -------------------------------------------------------

  defp row_origin(%{origin: true, top: top}), do: top
  defp row_origin(_term), do: 0

  defp move_to(term, x, y) do
    %{
      term
      | x: x |> max(0) |> min(term.cols - 1),
        y: y |> max(0) |> min(term.rows - 1),
        pending_wrap: false
    }
  end

  defp home(term), do: %{term | x: 0, y: row_origin(term), pending_wrap: false}

  defp cursor_position(term, params) do
    row = param(params, 0, 1) - 1
    col = param(params, 1, 1) - 1

    if term.origin do
      x = min(col, term.cols - 1)
      y = max(term.top, min(term.top + row, term.bottom))
      %{term | x: x, y: y, pending_wrap: false}
    else
      move_to(term, col, row)
    end
  end

  defp cursor_up(term, n) do
    limit = if term.y >= term.top, do: term.top, else: 0
    %{term | y: max(term.y - n, limit), pending_wrap: false}
  end

  defp cursor_down(term, n) do
    limit = if term.y <= term.bottom, do: term.bottom, else: term.rows - 1
    %{term | y: min(term.y + n, limit), pending_wrap: false}
  end

  defp save_cursor(term) do
    saved = %{
      x: term.x,
      y: term.y,
      pending_wrap: term.pending_wrap,
      origin: term.origin,
      g0: term.g0,
      g1: term.g1,
      shift1: term.shift1
    }

    %{term | saved: saved}
  end

  defp restore_cursor(%{saved: nil} = term),
    do: %{term | x: 0, y: 0, pending_wrap: false, origin: false}

  defp restore_cursor(%{saved: s} = term) do
    %{
      term
      | x: min(s.x, term.cols - 1),
        y: min(s.y, term.rows - 1),
        pending_wrap: s.pending_wrap,
        origin: s.origin,
        g0: s.g0,
        g1: s.g1,
        shift1: s.shift1
    }
  end

  defp set_scroll_region(term, params) do
    top = param(params, 0, 1) - 1
    bottom = min(param(params, 1, term.rows), term.rows) - 1

    if top < bottom do
      home(%{term | top: top, bottom: bottom})
    else
      term
    end
  end

  defp default_tabs(cols) do
    for i <- 8..(cols - 1)//8, cols > 8, into: MapSet.new(), do: i
  end

  defp clear_tabs(term, 0), do: %{term | tabs: MapSet.delete(term.tabs, term.x)}
  defp clear_tabs(term, 3), do: %{term | tabs: MapSet.new()}
  defp clear_tabs(term, _mode), do: term

  defp tab_forward(term, n) do
    x =
      Enum.reduce(1..max(n, 0)//1, term.x, fn _, cur ->
        if cur + 1 >= term.cols do
          term.cols - 1
        else
          Enum.find((cur + 1)..(term.cols - 1)//1, term.cols - 1, &MapSet.member?(term.tabs, &1))
        end
      end)

    %{term | x: x, pending_wrap: false}
  end

  defp tab_backward(term, n) do
    x =
      Enum.reduce(1..max(n, 0)//1, term.x, fn _, cur ->
        if cur == 0 do
          0
        else
          Enum.find((cur - 1)..0//-1, 0, &MapSet.member?(term.tabs, &1))
        end
      end)

    %{term | x: x, pending_wrap: false}
  end

  # ---- printing --------------------------------------------------------------

  defp write_ascii(term, <<>>), do: term

  defp write_ascii(term, <<c, rest::binary>>) do
    term |> print_codepoint(c) |> write_ascii(rest)
  end

  defp print_codepoint(term, cp) when cp >= 0x80 and cp <= 0x9F, do: term

  defp print_codepoint(term, cp) do
    cp = if graphics?(term), do: dec_graphics(cp), else: cp
    str = <<cp::utf8>>

    case char_width(cp) do
      0 -> combine(term, str)
      w -> put_char(term, str, w)
    end
  end

  defp graphics?(%{shift1: true, g1: g1}), do: g1
  defp graphics?(%{g0: g0}), do: g0

  defp put_char(term, str, width) do
    term =
      if term.pending_wrap and term.autowrap do
        index(%{term | x: 0, pending_wrap: false})
      else
        term
      end

    term =
      if width == 2 and term.x + 1 == term.cols and term.autowrap do
        index(%{term | x: 0})
      else
        term
      end

    cols = term.cols
    x = min(term.x, cols - width)
    edge = x + width >= cols

    row =
      term.grid
      |> elem(term.y)
      |> then(fn r -> if term.insert, do: shift_right(r, x, width, cols), else: r end)
      |> clear_wide_edges(x, x + width - 1)
      |> put_cell(x, str)
      |> then(fn r -> if width == 2, do: Map.put(r, x + 1, :wide_cont), else: r end)

    %{
      term
      | grid: put_elem(term.grid, term.y, row),
        last_char: {str, width},
        x: if(edge, do: cols - 1, else: x + width),
        pending_wrap: edge and term.autowrap
    }
  end

  defp combine(%{pending_wrap: false, x: 0} = term, _mark), do: term

  defp combine(term, mark) do
    row = elem(term.grid, term.y)
    x0 = if term.pending_wrap, do: term.x, else: term.x - 1
    x = if Map.get(row, x0) == :wide_cont and x0 > 0, do: x0 - 1, else: x0

    base =
      case Map.get(row, x) do
        nil -> " "
        :wide_cont -> ""
        existing -> existing
      end

    combined = base <> mark

    if byte_size(combined) <= @max_cell_bytes do
      %{term | grid: put_elem(term.grid, term.y, Map.put(row, x, combined))}
    else
      term
    end
  end

  defp repeat_last(%{last_char: nil} = term, _n), do: term

  defp repeat_last(%{last_char: {str, width}} = term, n) do
    times = min(n, term.cols * term.rows)
    Enum.reduce(1..times//1, term, fn _, acc -> put_char(acc, str, width) end)
  end

  # ---- scrolling, erasing, editing -------------------------------------------

  defp index(term) do
    cond do
      term.y == term.bottom ->
        scroll_up(%{term | pending_wrap: false}, term.top, term.bottom, 1)

      term.y + 1 < term.rows ->
        %{term | y: term.y + 1, pending_wrap: false}

      true ->
        %{term | pending_wrap: false}
    end
  end

  defp reverse_index(term) do
    cond do
      term.y == term.top ->
        scroll_down(%{term | pending_wrap: false}, term.top, term.bottom, 1)

      term.y > 0 ->
        %{term | y: term.y - 1, pending_wrap: false}

      true ->
        %{term | pending_wrap: false}
    end
  end

  defp scroll_up(term, top, bottom, n) do
    region_len = bottom - top + 1
    k = min(n, region_len)

    if k <= 0 do
      term
    else
      rows = Tuple.to_list(term.grid)
      before = Enum.slice(rows, 0, top)
      region = Enum.slice(rows, top, region_len)
      after_rows = Enum.slice(rows, bottom + 1, term.rows - bottom - 1)
      shifted = Enum.drop(region, k) ++ List.duplicate(%{}, k)
      %{term | grid: List.to_tuple(before ++ shifted ++ after_rows)}
    end
  end

  defp scroll_down(term, top, bottom, n) do
    region_len = bottom - top + 1
    k = min(n, region_len)

    if k <= 0 do
      term
    else
      rows = Tuple.to_list(term.grid)
      before = Enum.slice(rows, 0, top)
      region = Enum.slice(rows, top, region_len)
      after_rows = Enum.slice(rows, bottom + 1, term.rows - bottom - 1)
      shifted = List.duplicate(%{}, k) ++ Enum.take(region, region_len - k)
      %{term | grid: List.to_tuple(before ++ shifted ++ after_rows)}
    end
  end

  defp erase_line(term, mode) do
    term = %{term | pending_wrap: false}

    case mode do
      0 -> modify_row(term, term.y, &clear_range(&1, term.x, term.cols - 1))
      1 -> modify_row(term, term.y, &clear_range(&1, 0, term.x))
      2 -> %{term | grid: put_elem(term.grid, term.y, %{})}
      _ -> term
    end
  end

  defp erase_display(term, 0) do
    term = erase_line(term, 0)
    clear_rows(term, term.y + 1, term.rows - 1)
  end

  defp erase_display(term, 1) do
    term = erase_line(term, 1)
    clear_rows(term, 0, term.y - 1)
  end

  defp erase_display(term, mode) when mode in [2, 3] do
    %{term | grid: fresh_grid(term.rows), pending_wrap: false}
  end

  defp erase_display(term, _mode), do: term

  defp erase_chars(term, n) do
    hi = min(term.x + n, term.cols) - 1
    modify_row(%{term | pending_wrap: false}, term.y, &clear_range(&1, term.x, hi))
  end

  defp insert_chars(term, n) do
    modify_row(%{term | pending_wrap: false}, term.y, &shift_right(&1, term.x, n, term.cols))
  end

  defp delete_chars(term, n) do
    modify_row(%{term | pending_wrap: false}, term.y, &shift_left(&1, term.x, n, term.cols))
  end

  defp insert_lines(term, n) do
    if term.top <= term.y and term.y <= term.bottom do
      %{scroll_down(term, term.y, term.bottom, n) | x: 0}
    else
      term
    end
  end

  defp delete_lines(term, n) do
    if term.top <= term.y and term.y <= term.bottom do
      %{scroll_up(term, term.y, term.bottom, n) | x: 0}
    else
      term
    end
  end

  defp alternate_screen(%{alt: nil} = term, true) do
    %{term | alt: term.grid, grid: fresh_grid(term.rows), pending_wrap: false}
  end

  defp alternate_screen(%{alt: main} = term, false) when not is_nil(main) do
    %{term | grid: main, alt: nil, pending_wrap: false}
  end

  defp alternate_screen(term, _on), do: term

  # ---- row helpers -----------------------------------------------------------

  defp fresh_grid(rows), do: List.duplicate(%{}, rows) |> List.to_tuple()

  defp modify_row(term, y, fun),
    do: %{term | grid: put_elem(term.grid, y, fun.(elem(term.grid, y)))}

  defp put_cell(row, x, " "), do: Map.delete(row, x)
  defp put_cell(row, x, str), do: Map.put(row, x, str)

  defp clear_wide_edges(row, lo, hi) do
    row = if lo > 0 and Map.get(row, lo) == :wide_cont, do: Map.delete(row, lo - 1), else: row
    if Map.get(row, hi + 1) == :wide_cont, do: Map.delete(row, hi + 1), else: row
  end

  defp clear_range(row, lo, hi) when lo > hi, do: row

  defp clear_range(row, lo, hi) do
    row = clear_wide_edges(row, lo, hi)
    Map.reject(row, fn {col, _} -> col >= lo and col <= hi end)
  end

  defp clear_rows(term, lo, hi) when lo > hi, do: term

  defp clear_rows(term, lo, hi) do
    grid = Enum.reduce(lo..hi, term.grid, &put_elem(&2, &1, %{}))
    %{term | grid: grid}
  end

  defp shift_right(row, x, n, cols) do
    n = min(n, cols - x)

    Enum.reduce(row, %{}, fn {col, val}, acc ->
      cond do
        col < x -> Map.put(acc, col, val)
        col + n < cols -> Map.put(acc, col + n, val)
        true -> acc
      end
    end)
  end

  defp shift_left(row, x, n, cols) do
    n = min(n, cols - x)

    Enum.reduce(row, %{}, fn {col, val}, acc ->
      cond do
        col < x -> Map.put(acc, col, val)
        col >= x + n and col < cols -> Map.put(acc, col - n, val)
        true -> acc
      end
    end)
  end

  defp resize_grid(grid, cols, rows, drop) do
    existing = Tuple.to_list(grid)

    kept =
      existing
      |> Enum.drop(drop)
      |> Enum.take(rows)
      |> Enum.map(fn row ->
        trimmed = Map.reject(row, fn {col, _} -> col >= cols end)

        case Map.get(trimmed, cols - 1) do
          <<cp::utf8, _::binary>> ->
            if char_width(cp) == 2, do: Map.delete(trimmed, cols - 1), else: trimmed

          _ ->
            trimmed
        end
      end)

    pad = max(rows - length(kept), 0)
    List.to_tuple(kept ++ List.duplicate(%{}, pad))
  end

  defp render_row(row) when map_size(row) == 0, do: ""

  defp render_row(row) do
    last = row |> Map.keys() |> Enum.max()

    0..last
    |> Enum.map(fn i ->
      case Map.get(row, i) do
        nil -> " "
        :wide_cont -> ""
        str -> str
      end
    end)
    |> IO.iodata_to_binary()
  end

  # ---- character tables ------------------------------------------------------

  defp char_width(c) when c < 0x300, do: 1

  defp char_width(n) do
    cond do
      (n >= 0x0300 and n <= 0x036F) or (n >= 0x0483 and n <= 0x0489) or
        (n >= 0x0591 and n <= 0x05BD) or (n >= 0x0610 and n <= 0x061A) or
        (n >= 0x064B and n <= 0x065F) or (n >= 0x0E31 and n <= 0x0E3A) or
        (n >= 0x1AB0 and n <= 0x1AFF) or (n >= 0x1DC0 and n <= 0x1DFF) or
        (n >= 0x200B and n <= 0x200F) or (n >= 0x20D0 and n <= 0x20FF) or
        (n >= 0xFE00 and n <= 0xFE0F) or (n >= 0xFE20 and n <= 0xFE2F) or
          (n >= 0xE0100 and n <= 0xE01EF) ->
        0

      (n >= 0x1100 and n <= 0x115F) or (n >= 0x2E80 and n <= 0x303E) or
        (n >= 0x3041 and n <= 0x33FF) or (n >= 0x3400 and n <= 0x4DBF) or
        (n >= 0x4E00 and n <= 0x9FFF) or (n >= 0xA000 and n <= 0xA4CF) or
        (n >= 0xAC00 and n <= 0xD7A3) or (n >= 0xF900 and n <= 0xFAFF) or
        (n >= 0xFE30 and n <= 0xFE4F) or (n >= 0xFF00 and n <= 0xFF60) or
        (n >= 0xFFE0 and n <= 0xFFE6) or (n >= 0x1F300 and n <= 0x1F64F) or
        (n >= 0x1F900 and n <= 0x1F9FF) or (n >= 0x20000 and n <= 0x2FFFD) or
          (n >= 0x30000 and n <= 0x3FFFD) ->
        2

      true ->
        1
    end
  end

  defp dec_graphics(0x5F), do: 0x20
  defp dec_graphics(0x60), do: 0x25C6
  defp dec_graphics(0x61), do: 0x2592
  defp dec_graphics(0x66), do: 0x00B0
  defp dec_graphics(0x67), do: 0x00B1
  defp dec_graphics(0x6A), do: 0x2518
  defp dec_graphics(0x6B), do: 0x2510
  defp dec_graphics(0x6C), do: 0x250C
  defp dec_graphics(0x6D), do: 0x2514
  defp dec_graphics(0x6E), do: 0x253C
  defp dec_graphics(0x6F), do: 0x23BA
  defp dec_graphics(0x70), do: 0x23BB
  defp dec_graphics(0x71), do: 0x2500
  defp dec_graphics(0x72), do: 0x23BC
  defp dec_graphics(0x73), do: 0x23BD
  defp dec_graphics(0x74), do: 0x251C
  defp dec_graphics(0x75), do: 0x2524
  defp dec_graphics(0x76), do: 0x2534
  defp dec_graphics(0x77), do: 0x252C
  defp dec_graphics(0x78), do: 0x2502
  defp dec_graphics(0x79), do: 0x2264
  defp dec_graphics(0x7A), do: 0x2265
  defp dec_graphics(0x7B), do: 0x03C0
  defp dec_graphics(0x7C), do: 0x2260
  defp dec_graphics(0x7D), do: 0x00A3
  defp dec_graphics(0x7E), do: 0x00B7
  defp dec_graphics(c), do: c
end
