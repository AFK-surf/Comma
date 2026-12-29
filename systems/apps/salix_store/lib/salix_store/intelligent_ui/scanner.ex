defmodule SalixStore.IntelligentUI.Scanner do
  @moduledoc """
  Single-source-of-truth streaming and one-shot `<UI>...</UI>` scanner shared by
  `SalixAgent.SendMessageDraftStream` and `SalixIM.InlineUI`.

  Correctly distinguishes real `<UI>` blocks from Markdown code contexts:
  - Fenced code blocks (` ``` ` and `~~~`, >= 3 repeating fence chars at line start,
    closed only by a matching fence char of >= length at line start).
  - Single-line inline code spans (`` `...` ``, ``` ``...`` ```, etc. with exact
    backtick-run matching; resets at newline so a stray backtick in prose never
    hides a subsequent `<UI>` block).
  - Inside `<UI ...>...</UI>`, distinguishes tag attributes, JS preamble / `{...}`
    expressions, and ordinary JSX text nodes so apostrophes (`Don't panic`),
    quotes (`27" monitor`), URLs (`https://example.com`), backticks, and globs
    (`src/*.ts`) in JSX text never swallow `</UI>`.

  Streaming mode (`new/0` + `advance/3`) is strictly O(delta_bytes) with zero
  backtracking and byte-exact equivalence between one-shot and arbitrary chunking.
  """

  defstruct mode: :normal,
            at_line_start?: true,
            fence_char: nil,
            fence_len: 0,
            inline_ticks: 0,
            # Byte offset of the first `<UI` outside code contexts, once found.
            ui_start: nil,
            # Byte offset just past the matching `</UI>` close tag, once closed.
            ui_end: nil,
            # Internal JSX-aware state while scanning inside `<UI ...>...</UI>`.
            ui_sub: :ui_open_tag,
            ui_tag_depth: 0,
            ui_brace_depth: 0,
            ui_stack: [],
            ui_str: nil,
            ui_escape?: false,
            ui_comment: nil,
            scanned_bytes: 0

  @type ui_sub :: :ui_open_tag | :preamble | :tag | :close_tag | :jsx_text | :expr

  @type t :: %__MODULE__{
          mode: :normal | :fence | :inline_code | :in_ui | :done,
          at_line_start?: boolean(),
          fence_char: byte() | nil,
          fence_len: non_neg_integer(),
          inline_ticks: non_neg_integer(),
          ui_start: non_neg_integer() | nil,
          ui_end: non_neg_integer() | nil,
          ui_sub: ui_sub(),
          ui_tag_depth: non_neg_integer(),
          ui_brace_depth: non_neg_integer(),
          ui_stack: list(),
          ui_str: byte() | nil,
          ui_escape?: boolean(),
          ui_comment: :line | :block | nil,
          scanned_bytes: non_neg_integer()
        }

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Extracts the first complete `<UI ...>...</UI>` block from `text`.
  Returns `:none` if no complete block exists outside Markdown code spans/fences.
  """
  @spec extract_first(String.t()) :: :none | {:ok, String.t(), String.t(), String.t()}
  def extract_first(text) when is_binary(text) do
    st = advance(new(), text, true)

    case {st.ui_start, st.ui_end} do
      {start_pos, end_pos} when is_integer(start_pos) and is_integer(end_pos) ->
        total = byte_size(text)
        before_text = binary_part(text, 0, start_pos)
        ui_src = binary_part(text, start_pos, end_pos - start_pos)
        after_text = binary_part(text, end_pos, total - end_pos)
        {:ok, before_text, ui_src, after_text}

      _ ->
        :none
    end
  end

  @doc """
  Strict extraction for final message commit (`SalixIM.InlineUI`).
  Distinguishes:
  - `:none` — no `<UI` outside Markdown code contexts
  - `{:ok, before_text, ui_src, after_text}` — exactly one complete `<UI>...</UI>`
  - `{:error, :unclosed_ui}` — contains `<UI` outside code contexts without `</UI>`
  - `{:error, :multiple_ui}` — contains more than one `<UI>` block
  """
  @spec extract_single(String.t()) ::
          :none
          | {:ok, String.t(), String.t(), String.t()}
          | {:error, :unclosed_ui | :multiple_ui}
  def extract_single(text) when is_binary(text) do
    st = advance(new(), text, true)

    case {st.ui_start, st.ui_end} do
      {nil, _} ->
        :none

      {start_pos, nil} when is_integer(start_pos) ->
        {:error, :unclosed_ui}

      {start_pos, end_pos} when is_integer(start_pos) and is_integer(end_pos) ->
        total = byte_size(text)
        before_text = binary_part(text, 0, start_pos)
        ui_src = binary_part(text, start_pos, end_pos - start_pos)
        after_text = binary_part(text, end_pos, total - end_pos)

        if has_ui_tag?(after_text) do
          {:error, :multiple_ui}
        else
          {:ok, before_text, ui_src, after_text}
        end
    end
  end

  @doc """
  Returns true if `text` contains any `<UI` opening tag outside Markdown code fences/spans.
  """
  @spec has_ui_tag?(String.t()) :: boolean()
  def has_ui_tag?(text) when is_binary(text) do
    st = advance(new(), text, true)
    is_integer(st.ui_start)
  end

  @doc """
  Inspects a post-`</UI>` suffix for streaming draft projection.
  Preserves Markdown code fences/spans; if a second non-code `<UI` tag begins,
  returns `{:multiple, safe_prefix_before_second_ui}` so raw `<UI>` source is
  never echoed into draft text.
  """
  @spec safe_suffix(String.t()) :: {:ok, String.t()} | {:multiple, String.t()}
  def safe_suffix(""), do: {:ok, ""}

  def safe_suffix(suffix) when is_binary(suffix) do
    st = advance(new(), suffix, false)

    case st.ui_start do
      nil -> {:ok, suffix}
      start_pos when is_integer(start_pos) -> {:multiple, binary_part(suffix, 0, start_pos)}
    end
  end

  @doc """
  Strips all non-code `<UI>...</UI>` blocks (and any trailing unclosed `<UI>...`)
  from `text`, preserving surrounding prose and Markdown code fences/spans.
  Used as a safe fallback when terminal projection rejects invalid/multiple/unclosed `<UI>`.
  """
  @spec strip_ui_blocks(String.t()) :: String.t()
  def strip_ui_blocks(text) when is_binary(text) do
    do_strip_ui_blocks(text, [])
  end

  defp do_strip_ui_blocks("", acc) do
    acc
    |> Enum.reverse()
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp do_strip_ui_blocks(text, acc) do
    st = advance(new(), text, true)

    case {st.ui_start, st.ui_end} do
      {nil, _} ->
        do_strip_ui_blocks("", [String.trim(text) | acc])

      {start_pos, nil} when is_integer(start_pos) ->
        before = binary_part(text, 0, start_pos) |> String.trim()
        do_strip_ui_blocks("", [before | acc])

      {start_pos, end_pos} when is_integer(start_pos) and is_integer(end_pos) ->
        before = binary_part(text, 0, start_pos) |> String.trim()
        rest = binary_part(text, end_pos, byte_size(text) - end_pos)
        do_strip_ui_blocks(rest, [before | acc])
    end
  end

  @doc """
  One-shot streaming projection for a full or partial text buffer (used by
  `publish_terminal_reply` and tests).
  Returns `:none` or `{:ok, prefix, ui_src, suffix, closed?}`.
  """
  @spec project_streaming(String.t()) ::
          :none | {:ok, String.t(), String.t(), String.t(), boolean()}
  def project_streaming(text) when is_binary(text) do
    st = advance(new(), text, true)
    slice_state(st, text)
  end

  @doc """
  Incrementally advances the scanner over `full_text` starting from
  `state.scanned_bytes` (O(new_bytes), zero backtracking).
  """
  @spec advance(t(), String.t(), boolean()) :: t()
  def advance(%__MODULE__{mode: :done} = st, full_text, _eof?) when is_binary(full_text) do
    %{st | scanned_bytes: byte_size(full_text)}
  end

  def advance(%__MODULE__{} = st, full_text, eof?) when is_binary(full_text) do
    total = byte_size(full_text)

    if st.scanned_bytes >= total do
      st
    else
      scan(st, full_text, st.scanned_bytes, total, eof?)
    end
  end

  @doc """
  Returns the current streaming slice `{:ok, prefix, ui_src, suffix, closed?}`
  or `:none` if no `<UI` has been opened yet.
  """
  @spec slice_state(t(), String.t()) ::
          :none | {:ok, String.t(), String.t(), String.t(), boolean()}
  def slice_state(%__MODULE__{ui_start: nil}, _full_text), do: :none

  def slice_state(%__MODULE__{ui_start: start_pos, ui_end: nil}, full_text) do
    total = byte_size(full_text)
    prefix = binary_part(full_text, 0, start_pos)
    ui_src = binary_part(full_text, start_pos, total - start_pos)
    {:ok, prefix, ui_src, "", false}
  end

  def slice_state(%__MODULE__{ui_start: start_pos, ui_end: end_pos}, full_text) do
    total = byte_size(full_text)
    prefix = binary_part(full_text, 0, start_pos)
    ui_src = binary_part(full_text, start_pos, end_pos - start_pos)
    suffix = binary_part(full_text, end_pos, total - end_pos)
    {:ok, prefix, ui_src, suffix, true}
  end

  # ---- Main state machine ----

  defp scan(st, _text, pos, total, _eof?) when pos >= total do
    %{st | scanned_bytes: pos}
  end

  defp scan(%__MODULE__{mode: :done} = st, _text, _pos, total, _eof?) do
    %{st | scanned_bytes: total}
  end

  # Inside normal Markdown text
  defp scan(%__MODULE__{mode: :normal} = st, text, pos, total, eof?) do
    ch = :binary.at(text, pos)

    cond do
      ch == ?\n ->
        scan(%{st | at_line_start?: true}, text, pos + 1, total, eof?)

      ch == ?\r ->
        scan(st, text, pos + 1, total, eof?)

      st.at_line_start? and ch in [?\s, ?\t] ->
        scan(st, text, pos + 1, total, eof?)

      st.at_line_start? and ch in [?`, ?~] ->
        {run_len, after_run} = count_run(text, pos, total, ch)

        cond do
          not eof? and after_run == total ->
            %{st | scanned_bytes: pos}

          run_len >= 3 ->
            next_pos = skip_to_newline(text, after_run, total)

            scan(
              %{
                st
                | mode: :fence,
                  fence_char: ch,
                  fence_len: run_len,
                  at_line_start?: false
              },
              text,
              next_pos,
              total,
              eof?
            )

          ch == ?` ->
            scan(
              %{st | mode: :inline_code, inline_ticks: run_len, at_line_start?: false},
              text,
              after_run,
              total,
              eof?
            )

          true ->
            scan(%{st | at_line_start?: false}, text, after_run, total, eof?)
        end

      ch == ?` ->
        {run_len, after_run} = count_run(text, pos, total, ?`)

        if not eof? and after_run == total do
          %{st | scanned_bytes: pos}
        else
          scan(
            %{st | mode: :inline_code, inline_ticks: run_len, at_line_start?: false},
            text,
            after_run,
            total,
            eof?
          )
        end

      ch == ?< ->
        rem_bytes = total - pos

        cond do
          rem_bytes < 4 ->
            if eof? do
              scan(%{st | at_line_start?: false}, text, pos + 1, total, eof?)
            else
              prefix = binary_part(text, pos, rem_bytes)

              if String.starts_with?("<UI", prefix) or prefix == "<UI" do
                %{st | scanned_bytes: pos}
              else
                scan(%{st | at_line_start?: false}, text, pos + 1, total, eof?)
              end
            end

          binary_part(text, pos, 3) == "<UI" and
              :binary.at(text, pos + 3) in [?\s, ?\t, ?\n, ?\r, ?>] ->
            next_sub = if :binary.at(text, pos + 3) == ?>, do: :preamble, else: :ui_open_tag
            next_pos = if :binary.at(text, pos + 3) == ?>, do: pos + 4, else: pos + 3

            scan(
              %{
                st
                | mode: :in_ui,
                  ui_start: pos,
                  ui_sub: next_sub,
                  ui_tag_depth: 0,
                  ui_brace_depth: 0,
                  ui_stack: [],
                  ui_str: nil,
                  ui_escape?: false,
                  ui_comment: nil,
                  at_line_start?: false
              },
              text,
              next_pos,
              total,
              eof?
            )

          true ->
            scan(%{st | at_line_start?: false}, text, pos + 1, total, eof?)
        end

      true ->
        scan(%{st | at_line_start?: false}, text, pos + 1, total, eof?)
    end
  end

  # Inside fenced code block
  defp scan(%__MODULE__{mode: :fence} = st, text, pos, total, eof?) do
    ch = :binary.at(text, pos)

    cond do
      ch == ?\n ->
        scan(%{st | at_line_start?: true}, text, pos + 1, total, eof?)

      ch == ?\r ->
        scan(st, text, pos + 1, total, eof?)

      st.at_line_start? and ch in [?\s, ?\t] ->
        scan(st, text, pos + 1, total, eof?)

      st.at_line_start? and ch == st.fence_char ->
        {run_len, after_run} = count_run(text, pos, total, ch)

        cond do
          not eof? and after_run == total ->
            %{st | scanned_bytes: pos}

          run_len >= st.fence_len and rest_of_line_blank?(text, after_run, total, eof?) == :wait ->
            %{st | scanned_bytes: pos}

          run_len >= st.fence_len and rest_of_line_blank?(text, after_run, total, eof?) == true ->
            next_pos = skip_to_newline(text, after_run, total)

            scan(
              %{st | mode: :normal, fence_char: nil, fence_len: 0, at_line_start?: false},
              text,
              next_pos,
              total,
              eof?
            )

          true ->
            scan(%{st | at_line_start?: false}, text, after_run, total, eof?)
        end

      true ->
        scan(%{st | at_line_start?: false}, text, pos + 1, total, eof?)
    end
  end

  # Inside inline code span (`...`) — resets at newline so stray backticks never swallow `<UI>`
  # and chunked vs one-shot scanning requires zero cross-newline lookahead.
  defp scan(%__MODULE__{mode: :inline_code} = st, text, pos, total, eof?) do
    ch = :binary.at(text, pos)

    cond do
      ch == ?\n ->
        scan(
          %{st | mode: :normal, inline_ticks: 0, at_line_start?: true},
          text,
          pos + 1,
          total,
          eof?
        )

      ch == ?` ->
        {run_len, after_run} = count_run(text, pos, total, ?`)

        cond do
          not eof? and after_run == total ->
            %{st | scanned_bytes: pos}

          run_len == st.inline_ticks ->
            scan(
              %{st | mode: :normal, inline_ticks: 0, at_line_start?: false},
              text,
              after_run,
              total,
              eof?
            )

          true ->
            scan(st, text, after_run, total, eof?)
        end

      true ->
        scan(st, text, pos + 1, total, eof?)
    end
  end

  # ---- Inside `<UI ...>...</UI>`: JSX-context-aware state machine ----

  # JS line comment (only reachable from :preamble or :expr)
  defp scan(%__MODULE__{mode: :in_ui, ui_comment: :line} = st, text, pos, total, eof?) do
    if :binary.at(text, pos) == ?\n do
      scan(%{st | ui_comment: nil}, text, pos + 1, total, eof?)
    else
      scan(st, text, pos + 1, total, eof?)
    end
  end

  # JS block comment (only reachable from :preamble or :expr)
  defp scan(%__MODULE__{mode: :in_ui, ui_comment: :block} = st, text, pos, total, eof?) do
    ch = :binary.at(text, pos)

    cond do
      ch == ?* and pos + 1 == total and not eof? ->
        %{st | scanned_bytes: pos}

      ch == ?* and pos + 1 < total and :binary.at(text, pos + 1) == ?/ ->
        scan(%{st | ui_comment: nil}, text, pos + 2, total, eof?)

      true ->
        scan(st, text, pos + 1, total, eof?)
    end
  end

  # JS string / attribute string / template literal (only reachable from :ui_open_tag, :preamble, :tag, :expr)
  defp scan(%__MODULE__{mode: :in_ui, ui_str: quote_ch} = st, text, pos, total, eof?)
       when is_integer(quote_ch) do
    ch = :binary.at(text, pos)

    cond do
      st.ui_escape? ->
        scan(%{st | ui_escape?: false}, text, pos + 1, total, eof?)

      ch == ?\\ ->
        scan(%{st | ui_escape?: true}, text, pos + 1, total, eof?)

      ch == quote_ch ->
        scan(%{st | ui_str: nil, ui_escape?: false}, text, pos + 1, total, eof?)

      true ->
        scan(st, text, pos + 1, total, eof?)
    end
  end

  # 1. Inside `<UI ...>` opening tag attributes
  defp scan(%__MODULE__{mode: :in_ui, ui_sub: :ui_open_tag} = st, text, pos, total, eof?) do
    ch = :binary.at(text, pos)

    cond do
      ch in [?", ?'] ->
        scan(%{st | ui_str: ch, ui_escape?: false}, text, pos + 1, total, eof?)

      ch == ?{ ->
        scan(
          %{st | ui_sub: :expr, ui_brace_depth: 1, ui_stack: [{:ui_open_tag, 0} | st.ui_stack]},
          text,
          pos + 1,
          total,
          eof?
        )

      ch == ?> ->
        scan(%{st | ui_sub: :preamble}, text, pos + 1, total, eof?)

      true ->
        scan(st, text, pos + 1, total, eof?)
    end
  end

  # 2. Inside `<UI>` JS preamble (const data = useData(...); const [x, setX] = useState(...);)
  defp scan(%__MODULE__{mode: :in_ui, ui_sub: :preamble} = st, text, pos, total, eof?) do
    ch = :binary.at(text, pos)

    cond do
      ch in [?", ?', ?`] ->
        scan(%{st | ui_str: ch, ui_escape?: false}, text, pos + 1, total, eof?)

      ch == ?/ ->
        cond do
          pos + 1 == total and not eof? ->
            %{st | scanned_bytes: pos}

          pos + 1 < total and :binary.at(text, pos + 1) == ?/ ->
            scan(%{st | ui_comment: :line}, text, pos + 2, total, eof?)

          pos + 1 < total and :binary.at(text, pos + 1) == ?* ->
            scan(%{st | ui_comment: :block}, text, pos + 2, total, eof?)

          true ->
            scan(st, text, pos + 1, total, eof?)
        end

      ch == ?< ->
        case match_ui_close_tag(text, pos, total, eof?) do
          {:matched, end_pos} ->
            %{st | mode: :done, ui_end: end_pos, scanned_bytes: total}

          :wait ->
            %{st | scanned_bytes: pos}

          {:no, _next_pos} ->
            cond do
              pos + 1 == total and not eof? ->
                %{st | scanned_bytes: pos}

              pos + 1 < total and :binary.at(text, pos + 1) in ?A..?Z ->
                scan(%{st | ui_sub: :tag, ui_tag_depth: 1}, text, pos + 2, total, eof?)

              true ->
                scan(st, text, pos + 1, total, eof?)
            end
        end

      true ->
        scan(st, text, pos + 1, total, eof?)
    end
  end

  # 3. Inside a JSX opening tag `<Component attr="val" prop={expr}>` or `<Component />`
  defp scan(%__MODULE__{mode: :in_ui, ui_sub: :tag} = st, text, pos, total, eof?) do
    ch = :binary.at(text, pos)

    cond do
      ch in [?", ?'] ->
        scan(%{st | ui_str: ch, ui_escape?: false}, text, pos + 1, total, eof?)

      ch == ?{ ->
        scan(
          %{
            st
            | ui_sub: :expr,
              ui_brace_depth: 1,
              ui_stack: [{:tag, st.ui_tag_depth} | st.ui_stack]
          },
          text,
          pos + 1,
          total,
          eof?
        )

      ch == ?/ ->
        cond do
          pos + 1 == total and not eof? ->
            %{st | scanned_bytes: pos}

          pos + 1 < total and :binary.at(text, pos + 1) == ?> ->
            next_st = pop_closed_jsx_tag(st)
            scan(next_st, text, pos + 2, total, eof?)

          true ->
            scan(st, text, pos + 1, total, eof?)
        end

      ch == ?> ->
        scan(%{st | ui_sub: :jsx_text}, text, pos + 1, total, eof?)

      true ->
        scan(st, text, pos + 1, total, eof?)
    end
  end

  # 4. Inside a JSX closing tag `</Component>`
  defp scan(%__MODULE__{mode: :in_ui, ui_sub: :close_tag} = st, text, pos, total, eof?) do
    if :binary.at(text, pos) == ?> do
      next_st = pop_closed_jsx_tag(st)
      scan(next_st, text, pos + 1, total, eof?)
    else
      scan(st, text, pos + 1, total, eof?)
    end
  end

  # 5. Inside ordinary JSX text (quotes, apostrophes, backticks, `//`, `/*` are ALL literal text!)
  defp scan(%__MODULE__{mode: :in_ui, ui_sub: :jsx_text} = st, text, pos, total, eof?) do
    ch = :binary.at(text, pos)

    cond do
      ch == ?{ ->
        scan(
          %{
            st
            | ui_sub: :expr,
              ui_brace_depth: 1,
              ui_stack: [{:jsx_text, st.ui_tag_depth} | st.ui_stack]
          },
          text,
          pos + 1,
          total,
          eof?
        )

      ch == ?< ->
        case match_ui_close_tag(text, pos, total, eof?) do
          {:matched, end_pos} ->
            %{st | mode: :done, ui_end: end_pos, scanned_bytes: total}

          :wait ->
            %{st | scanned_bytes: pos}

          {:no, next_pos} ->
            cond do
              pos + 1 == total and not eof? ->
                %{st | scanned_bytes: pos}

              pos + 1 < total and :binary.at(text, pos + 1) == ?/ ->
                scan(%{st | ui_sub: :close_tag}, text, max(pos + 2, next_pos), total, eof?)

              pos + 1 < total and :binary.at(text, pos + 1) in ?A..?Z ->
                scan(
                  %{st | ui_sub: :tag, ui_tag_depth: st.ui_tag_depth + 1},
                  text,
                  pos + 2,
                  total,
                  eof?
                )

              true ->
                scan(st, text, pos + 1, total, eof?)
            end
        end

      true ->
        scan(st, text, pos + 1, total, eof?)
    end
  end

  # 6. Inside `{...}` JS expression container
  defp scan(%__MODULE__{mode: :in_ui, ui_sub: :expr} = st, text, pos, total, eof?) do
    ch = :binary.at(text, pos)

    cond do
      ch in [?", ?', ?`] ->
        scan(%{st | ui_str: ch, ui_escape?: false}, text, pos + 1, total, eof?)

      ch == ?/ ->
        cond do
          pos + 1 == total and not eof? ->
            %{st | scanned_bytes: pos}

          pos + 1 < total and :binary.at(text, pos + 1) == ?/ ->
            scan(%{st | ui_comment: :line}, text, pos + 2, total, eof?)

          pos + 1 < total and :binary.at(text, pos + 1) == ?* ->
            scan(%{st | ui_comment: :block}, text, pos + 2, total, eof?)

          true ->
            scan(st, text, pos + 1, total, eof?)
        end

      ch == ?{ ->
        scan(%{st | ui_brace_depth: st.ui_brace_depth + 1}, text, pos + 1, total, eof?)

      ch == ?} ->
        if st.ui_brace_depth <= 1 do
          case st.ui_stack do
            [{return_sub, _saved_depth} | rest_stack] ->
              scan(
                %{st | ui_sub: return_sub, ui_brace_depth: 0, ui_stack: rest_stack},
                text,
                pos + 1,
                total,
                eof?
              )

            _ ->
              scan(%{st | ui_sub: :jsx_text, ui_brace_depth: 0}, text, pos + 1, total, eof?)
          end
        else
          scan(%{st | ui_brace_depth: st.ui_brace_depth - 1}, text, pos + 1, total, eof?)
        end

      ch == ?< ->
        cond do
          pos + 1 == total and not eof? ->
            %{st | scanned_bytes: pos}

          pos + 1 < total and :binary.at(text, pos + 1) in ?A..?Z ->
            # Nested JSX element inside `{...}`, e.g. `{(i) => <Item>Don't</Item>}` or `{cond && <Text>hi</Text>}`
            scan(
              %{
                st
                | ui_sub: :tag,
                  ui_tag_depth: st.ui_tag_depth + 1,
                  ui_stack: [{:expr, st.ui_brace_depth, st.ui_tag_depth} | st.ui_stack]
              },
              text,
              pos + 2,
              total,
              eof?
            )

          true ->
            scan(st, text, pos + 1, total, eof?)
        end

      true ->
        scan(st, text, pos + 1, total, eof?)
    end
  end

  defp pop_closed_jsx_tag(st) do
    new_depth = max(0, st.ui_tag_depth - 1)

    case st.ui_stack do
      [{:expr, saved_brace_depth, saved_tag_depth} | rest_stack]
      when new_depth == saved_tag_depth ->
        %{
          st
          | ui_sub: :expr,
            ui_tag_depth: new_depth,
            ui_brace_depth: saved_brace_depth,
            ui_stack: rest_stack
        }

      _ ->
        %{st | ui_sub: :jsx_text, ui_tag_depth: new_depth}
    end
  end

  # Matches `</UI>` or `</UI   >` (with optional whitespace before `>`).
  # Returns `{:matched, end_pos} | :wait | {:no, next_pos}` so repeated `</UI ` is strictly O(N).
  defp match_ui_close_tag(text, pos, total, eof?) do
    rem_bytes = total - pos

    cond do
      rem_bytes < 4 ->
        if not eof? and String.starts_with?("</UI", binary_part(text, pos, rem_bytes)) do
          :wait
        else
          {:no, pos + 1}
        end

      binary_part(text, pos, 4) != "</UI" ->
        {:no, pos + 1}

      true ->
        skip_close_ws(text, pos + 4, total, eof?)
    end
  end

  defp skip_close_ws(_text, pos, total, eof?) when pos >= total do
    if eof?, do: {:no, pos}, else: :wait
  end

  defp skip_close_ws(text, pos, total, eof?) do
    case :binary.at(text, pos) do
      ?> -> {:matched, pos + 1}
      ws when ws in [?\s, ?\t, ?\n, ?\r] -> skip_close_ws(text, pos + 1, total, eof?)
      _ -> {:no, pos}
    end
  end

  defp count_run(text, pos, total, ch), do: count_run_loop(text, pos, total, ch, 0)

  defp count_run_loop(text, pos, total, ch, acc) when pos < total do
    if :binary.at(text, pos) == ch do
      count_run_loop(text, pos + 1, total, ch, acc + 1)
    else
      {acc, pos}
    end
  end

  defp count_run_loop(_text, pos, _total, _ch, acc), do: {acc, pos}

  defp skip_to_newline(text, pos, total) when pos < total do
    if :binary.at(text, pos) == ?\n do
      pos
    else
      skip_to_newline(text, pos + 1, total)
    end
  end

  defp skip_to_newline(_text, pos, _total), do: pos

  defp rest_of_line_blank?(text, pos, total, eof?) when pos < total do
    case :binary.at(text, pos) do
      ?\n -> true
      ws when ws in [?\s, ?\t, ?\r] -> rest_of_line_blank?(text, pos + 1, total, eof?)
      _ -> false
    end
  end

  defp rest_of_line_blank?(_text, _pos, _total, true), do: true
  defp rest_of_line_blank?(_text, _pos, _total, false), do: :wait
end
