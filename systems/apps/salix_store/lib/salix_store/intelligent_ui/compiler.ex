defmodule SalixStore.IntelligentUI.Compiler do
  @moduledoc """
  Pure Elixir single-pass zero-copy binary compiler and trust-boundary validator
  for Comma Intelligent UI (`CIR v1`, `version: 6`, `format: "cir/1"`).

  Byte-level wire parity with PR 1 (`cir.ts`, `cirVm.ts`, `DeclarativeUiView.tsx`,
  `cir_vm.pion`):
  - PascalCase component node types (32 `CirNodeKind`s; SVG primitives compile
    directly into `Svg.props.shapes`).
  - Compact array-tuple expressions (`["op", ...args]`) with strictly acyclic
    forward references (`["ref", id]`, `id < currentIdx`), dynamic node props
    boxed as `{"$expr": id}`, and static literal props inlined directly.
  - Compact handler op arrays (`[["toggle", key]]`, `[["set", key, exprRef]]`,
    `[["inc", key, delta, min?, max?]]`, `[["copy", exprRef]]`,
    `[["request", exprRef]]`, `[["openUrl", exprRef]]`, `[["expand"]]`) bound
    directly to `node.onPress` / `node.onChange`.
  - Streaming truncation tolerance (`compile_stream/2`) with O(1) UTF-8 tail
    trimming and zero redundant JSON re-encoding.
  """

  require Logger
  alias SalixStore.Net.PublicHostPolicy

  @cir_version 6
  @cir_format "cir/1"

  # Shared hard budgets (byte-level parity with cir.ts)
  @max_source_bytes 64 * 1024
  @max_data_bytes 64 * 1024
  @max_payload_bytes 256 * 1024
  @max_nodes 500
  @max_depth 20
  @max_consts 1024
  @max_exprs 1024
  @max_expr_depth 24
  @max_handlers 256
  @max_handler_ops 32
  @max_svg_shapes 64
  @max_svg_depth 6
  @max_state_keys 128
  @max_state_bytes 32 * 1024
  @max_path_segments 16
  @max_summary_chars 4000
  @max_title_chars 200
  @max_small_metrics 2
  @max_small_list_items 4
  @max_small_actions 1
  @max_medium_metrics 4
  @max_medium_list_items 6
  @max_medium_actions 2
  @max_large_metrics 6
  @max_large_list_items 12
  @max_large_actions 4
  @max_tile_count_cap 10_000
  @zero_tile_counts %{metrics: 0, list_items: 0, actions: 0}

  @forbidden_keys MapSet.new(["__proto__", "constructor", "prototype"])
  @state_key_re ~r/\A[a-zA-Z_][a-zA-Z0-9_.]{0,63}\z/
  @hex_color_re ~r/\A#(?:[0-9a-fA-F]{6}|[0-9a-fA-F]{8})\z/
  @svg_path_re ~r/\A[MmLlHhVvCcSsQqTtAaZz0-9eE+\-.,\s]{1,4000}\z/
  @svg_points_re ~r/\A[0-9eE+\-.,\s]{1,4000}\z/
  @svg_dasharray_re ~r/\A[0-9.,\s]{1,64}\z/
  @svg_transform_re ~r/\A(?:\s*(?:translate|scale|rotate)\(\s*-?\d+(?:\.\d+)?(?:\s*[,\s]\s*-?\d+(?:\.\d+)?){0,2}\s*\)\s*){1,4}\z/
  @view_box_re ~r/\A\s*(-?\d+(?:\.\d+)?)\s+(-?\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s+(\d+(?:\.\d+)?)\s*\z/
  @safe_media_path_re ~r/\A\/(?:v1\/comma\/cas\/ui|cas|blobs|media)\/[a-zA-Z0-9._\-\/]{1,512}\z/
  @safe_cas_re ~r/\Acas:[a-zA-Z0-9._\-\/]{4,256}\z/
  @plain_icon_name_re ~r/\A[a-zA-Z0-9._\- ]{1,64}\z/
  @max_people 12
  @max_person_name_chars 60

  @allowed_glyph_icons ~w(
    sun moon cloud partly-cloudy rain snow clock calendar location bell check info tag
    train airplane car shopping-bag
    git-pr git-merge git-commit git-branch circle-dot file-text users message-square
    check-circle alert-circle
  )
  @allowed_brand_icons ~w(
    github linear jira slack notion figma stripe google gmail google-calendar google-drive
    google-meet zoom microsoft-teams outlook telegram wechat feishu dropbox hubspot monoid
  )
  @icon_aliases %{
    "git-pull-request" => "git-pr",
    "gcal" => "calendar",
    "stillfail" => "monoid",
    "still.fail" => "monoid",
    "still-fail" => "monoid"
  }
  @allowed_icons MapSet.new(@allowed_glyph_icons ++ @allowed_brand_icons)

  @semantic_paints MapSet.new([
                     "none",
                     "neutral",
                     "muted",
                     "brand",
                     "info",
                     "success",
                     "warning",
                     "error",
                     "fg",
                     "fg-primary",
                     "fg-secondary",
                     "fg-muted",
                     "fg-tertiary",
                     "bg",
                     "bg-primary",
                     "bg-secondary",
                     "accent"
                   ])

  @valid_node_kinds MapSet.new([
                      "Surface",
                      "Inset",
                      "Stack",
                      "Row",
                      "Grid",
                      "Divider",
                      "Match",
                      "Text",
                      "Metric",
                      "Badge",
                      "Progress",
                      "Gauge",
                      "Kv",
                      "Table",
                      "List",
                      "Item",
                      "Chart",
                      "RangeBar",
                      "Clock",
                      "Svg",
                      "Media",
                      "LinkCard",
                      "Diff",
                      "Tabs",
                      "Tab",
                      "Collapse",
                      "Slider",
                      "Stepper",
                      "Segmented",
                      "Toggle",
                      "Input",
                      "Button"
                    ])

  @svg_shape_tags MapSet.new([
                    "G",
                    "Path",
                    "Circle",
                    "Rect",
                    "Line",
                    "Polyline",
                    "Polygon",
                    "Text"
                  ])

  @valid_expr_ops MapSet.new([
                    "const",
                    "state",
                    "data",
                    "env",
                    "item",
                    "index",
                    "ref",
                    "add",
                    "plus",
                    "sub",
                    "mul",
                    "div",
                    "mod",
                    "neg",
                    "abs",
                    "floor",
                    "ceil",
                    "round",
                    "eq",
                    "neq",
                    "lt",
                    "lte",
                    "gt",
                    "gte",
                    "and",
                    "andVal",
                    "or",
                    "orVal",
                    "not",
                    "if",
                    "coalesce",
                    "concat",
                    "lower",
                    "upper",
                    "trim",
                    "includes",
                    "len",
                    "relTime",
                    "fmtNum",
                    "slice",
                    "get",
                    "count",
                    "sum",
                    "min",
                    "max",
                    "filter",
                    "map",
                    "sortBy"
                  ])

  @valid_handler_ops MapSet.new([
                       "set",
                       "toggle",
                       "inc",
                       "copy",
                       "request",
                       "openUrl",
                       "expand",
                       "refresh"
                     ])
  @valid_clocks ["none", "1m", "1s"]
  @valid_slot_types ["string", "number", "boolean", "array", "object"]
  @valid_match_keys ["small", "medium", "large", "regular", "expanded", "chat", "default"]

  # Per-component allowed prop whitelist (replaces blacklist)
  @allowed_props %{
    "Surface" =>
      MapSet.new(
        ~w(title icon subtitle meta badge status people tone source observedAt density padding)
      ),
    "Inset" => MapSet.new(~w(gap)),
    "Stack" => MapSet.new(~w(gap align)),
    "Row" => MapSet.new(~w(gap align justify wrap)),
    "Grid" => MapSet.new(~w(cols gap)),
    "Divider" => MapSet.new([]),
    "Match" => MapSet.new([]),
    "Text" => MapSet.new(~w(text role variant tone muted bold lines emphasis)),
    "Metric" => MapSet.new(~w(label value unit delta caption tone)),
    "Badge" => MapSet.new(~w(label tone status)),
    "Progress" => MapSet.new(~w(label value max valueText tone steps segments)),
    "Gauge" => MapSet.new(~w(value min max valueText label ends style tone)),
    "Kv" => MapSet.new(~w(items)),
    "Table" => MapSet.new(~w(columns rows align)),
    "List" => MapSet.new(~w(marker)),
    "Item" => MapSet.new(~w(title subtitle lead icon status people tone meta at badge)),
    "Chart" => MapSet.new(~w(chart title unit labels values from max highlight tone series)),
    "RangeBar" => MapSet.new(~w(label min max ticks ranges)),
    "Clock" => MapSet.new(~w(time showSeconds label)),
    "Svg" => MapSet.new(~w(viewBox width height ariaLabel shapes)),
    "Media" => MapSet.new(~w(src alt caption width height aspectRatio)),
    "LinkCard" => MapSet.new(~w(title label href detail domain favicon ogImage)),
    "Diff" => MapSet.new(~w(mode title beforeLabel afterLabel before after segments)),
    "Tabs" => MapSet.new(~w(id bind active)),
    "Tab" => MapSet.new(~w(id label badge)),
    "Collapse" => MapSet.new(~w(title subtitle open bind)),
    "Slider" => MapSet.new(~w(bind label min max step unit)),
    "Stepper" => MapSet.new(~w(bind label min max step unit)),
    "Segmented" => MapSet.new(~w(bind options label)),
    "Toggle" => MapSet.new(~w(bind label note style)),
    "Input" => MapSet.new(~w(bind placeholder label clearable)),
    "Button" => MapSet.new(~w(label variant tone disabled))
  }

  @type compile_error :: {:error, String.t(), String.t(), String.t()}

  @spec version() :: 6
  def version, do: @cir_version

  @spec format() :: String.t()
  def format, do: @cir_format

  @doc "Supported semantic glyph and brand icon whitelist for CIR v1."
  @spec allowed_icons() :: MapSet.t(String.t())
  def allowed_icons, do: @allowed_icons

  @spec cir_payload?(term()) :: boolean()
  def cir_payload?(%{"format" => @cir_format, "version" => @cir_version, "nodes" => nodes})
      when is_list(nodes),
      do: true

  def cir_payload?(_), do: false

  @doc "Extracts a normalized title from a compiled CIR v1 payload."
  @spec extract_title(map()) :: String.t() | nil
  def extract_title(%{"title" => title}) when is_binary(title) do
    t = String.trim(title)
    if t == "", do: nil, else: String.slice(t, 0, @max_title_chars)
  end

  def extract_title(%{"nodes" => nodes, "root" => root})
      when is_list(nodes) and is_integer(root) do
    case Enum.at(nodes, root) do
      %{"props" => %{"title" => title}} when is_binary(title) ->
        t = String.trim(title)
        if t == "", do: nil, else: String.slice(t, 0, @max_title_chars)

      _ ->
        nil
    end
  end

  def extract_title(_), do: nil

  @doc "Checks recursively whether any map key in `term` is a forbidden prototype-pollution key."
  @spec contains_forbidden_key?(term()) :: boolean()
  def contains_forbidden_key?(term) when is_map(term) do
    Enum.any?(term, fn {k, v} ->
      (is_binary(k) and MapSet.member?(@forbidden_keys, k)) or contains_forbidden_key?(v)
    end)
  end

  def contains_forbidden_key?(term) when is_list(term) do
    Enum.any?(term, &contains_forbidden_key?/1)
  end

  def contains_forbidden_key?(_), do: false

  # ============================================================================
  # Public Compile Entrypoints
  # ============================================================================

  @doc """
  Strictly compiles restricted JSX L1 source into a validated `CIR v1` map.

  Options:
  - `:data` — external JSON map bound to `useData(...)` (overrides inline default)
  - `:summary` — explicit standalone plain-text summary (1..4000 chars)
  - `:title` — optional title override
  - `:home_widget` — when `true`, enforces `$size == "small"` (legacy `"regular"`) tile budgets
  """
  @spec compile(String.t(), keyword()) :: {:ok, map()} | compile_error()
  def compile(source, opts \\ [])

  def compile(source, opts) when is_binary(source) and is_list(opts) do
    cond do
      byte_size(source) == 0 ->
        {:error, "code", "JSX source must not be empty",
         "Provide a <UI>...</UI> or <Surface>...</Surface> block"}

      byte_size(source) > @max_source_bytes ->
        {:error, "code", "JSX source exceeds 64 KiB limit", "Reduce UI template size"}

      not String.valid?(source) ->
        {:error, "code", "JSX source must be valid UTF-8", "Ensure valid UTF-8 encoding"}

      true ->
        do_compile(source, opts, false)
    end
  end

  def compile(_source, _opts) do
    {:error, "code", "code must be a string", "Provide restricted JSX source as a string"}
  end

  @doc """
  Streaming-tolerant compilation for arbitrary byte prefixes of `<UI>...</UI>`.
  Trims any incomplete trailing UTF-8 codepoint in O(1), auto-closes open tags,
  drops incomplete trailing tokens, and returns `{:ok, cir}` with `streaming: true`
  (or `false` once `</UI>` is closed).
  """
  @spec compile_stream_checked(String.t(), keyword()) ::
          {:ok, map()} | {:error, term()} | compile_error()
  def compile_stream_checked(source, opts \\ [])

  def compile_stream_checked(source, opts) when is_binary(source) and is_list(opts) do
    capped =
      if byte_size(source) > @max_source_bytes do
        binary_part(source, 0, @max_source_bytes)
      else
        source
      end

    safe_utf8 = trim_incomplete_utf8(capped)

    try do
      do_compile(safe_utf8, opts, true)
    rescue
      e ->
        Logger.warning(
          "IntelligentUI.Compiler.compile_stream unexpected error: #{inspect(e.__struct__)}: #{Exception.message(e)}"
        )

        {:error, :unexpected_exception}
    end
  end

  def compile_stream_checked(_source, _opts), do: {:error, :invalid_input}

  @spec compile_stream(String.t(), keyword()) :: {:ok, map()}
  def compile_stream(source, opts \\ [])

  def compile_stream(source, opts) when is_binary(source) and is_list(opts) do
    case compile_stream_checked(source, opts) do
      {:ok, cir} ->
        {:ok, cir}

      {:error, _} ->
        {:ok, streaming_placeholder_cir(opts)}

      {:error, _field, _reason, _hint} ->
        {:ok, streaming_placeholder_cir(opts)}
    end
  end

  def compile_stream(_source, opts) do
    {:ok, streaming_placeholder_cir(opts)}
  end

  # O(1) trim of up to 3 trailing bytes if a multi-byte UTF-8 sequence was cut mid-codepoint.
  defp trim_incomplete_utf8(<<>>), do: <<>>

  defp trim_incomplete_utf8(bin) do
    if String.valid?(bin) do
      bin
    else
      size = byte_size(bin)
      trim_utf8_tail(bin, size, min(size, 4))
    end
  end

  defp trim_utf8_tail(_bin, _size, 0), do: <<>>

  defp trim_utf8_tail(bin, size, drop) do
    candidate = binary_part(bin, 0, size - 1)

    if String.valid?(candidate) do
      candidate
    else
      trim_utf8_tail(candidate, size - 1, drop - 1)
    end
  end

  defp streaming_placeholder_cir(opts) do
    title =
      case Keyword.get(opts, :title) do
        t when is_binary(t) and t != "" -> String.slice(String.trim(t), 0, @max_title_chars)
        _ -> nil
      end

    summary =
      case Keyword.get(opts, :summary) do
        s when is_binary(s) and s != "" -> String.slice(String.trim(s), 0, @max_summary_chars)
        _ -> title || "Loading interactive view"
      end

    %{
      "version" => @cir_version,
      "format" => @cir_format,
      "summary" => summary,
      "streaming" => true,
      "clock" => "none",
      "consts" => [],
      "data" => %{},
      "state" => %{},
      "exprs" => [],
      "handlers" => [],
      "nodes" => [%{"type" => "Surface", "props" => %{}, "children" => []}],
      "root" => 0
    }
    |> maybe_put("title", title)
  end

  # ============================================================================
  # Compiler State & Pipeline
  # ============================================================================

  defmodule State do
    @moduledoc false
    defstruct streaming?: false,
              home_widget?: false,
              ext_data: nil,
              meta: %{},
              clock: "none",
              data: %{},
              data_var: nil,
              clock_var: nil,
              state_slots: %{},
              state_vars: %{},
              setter_vars: %{},
              derived_vars: %{},
              declared_vars: MapSet.new(),
              lambda_item: nil,
              lambda_index: nil,
              event_var: nil,
              consts_rev: [],
              const_index: %{},
              const_count: 0,
              exprs_rev: [],
              expr_depths: %{},
              expr_count: 0,
              handlers_rev: [],
              handler_count: 0,
              nodes_rev: [],
              node_count: 0,
              closed_ui_wrapper?: false
  end

  defp do_compile(source, opts, streaming?) do
    ext_data = Keyword.get(opts, :data)
    home_widget? = Keyword.get(opts, :home_widget, false) == true

    with :ok <- validate_external_data(ext_data) do
      st = %State{
        streaming?: streaming?,
        home_widget?: home_widget?,
        ext_data: ext_data,
        data: if(is_map(ext_data), do: ext_data, else: %{})
      }

      try do
        rest = skip_ws_and_comments(source)
        {has_ui_wrapper?, st, rest} = parse_optional_ui_open(rest, st)
        {st, rest} = parse_top_decls(rest, st)
        {has_return_paren?, rest} = skip_optional_return(rest)

        case parse_root_element(rest, st, has_ui_wrapper?, has_return_paren?) do
          {:ok, root_idx, st, after_root} ->
            {st, _after_close} =
              if has_ui_wrapper? do
                parse_ui_close(after_root, st)
              else
                check_trailing_eof(after_root, st)
              end

            finalize_cir(st, root_idx, opts, has_ui_wrapper?)

          {:streaming_empty, st} ->
            {:ok, streaming_placeholder_cir(opts_with_meta(opts, st.meta))}
        end
      catch
        {:compile_error, field, reason, hint} ->
          {:error, field, reason, hint}
      end
    end
  end

  defp opts_with_meta(opts, meta) do
    opts
    |> Keyword.put_new(:title, meta["title"])
    |> Keyword.put_new(:summary, meta["summary"])
  end

  defp validate_external_data(nil), do: :ok

  defp validate_external_data(data) when is_map(data) do
    cond do
      contains_forbidden_key?(data) ->
        {:error, "data", "data contains forbidden prototype key",
         "Remove __proto__, constructor, and prototype keys from data"}

      true ->
        case Jason.encode(data) do
          {:ok, encoded} when byte_size(encoded) <= @max_data_bytes ->
            :ok

          {:ok, _} ->
            {:error, "data", "data exceeds 64 KiB limit", "Reduce data payload size"}

          {:error, _} ->
            {:error, "data", "data is not JSON-encodable", "Pass a valid JSON object"}
        end
    end
  end

  defp validate_external_data(_) do
    {:error, "data", "data must be a JSON object", "Pass a JSON object for data"}
  end

  defp fail!(field, reason, hint \\ "Fix the JSX syntax or structure and retry") do
    throw({:compile_error, field, reason, hint})
  end

  # ============================================================================
  # Optional <UI ...> Wrapper & Closing Tag
  # ============================================================================

  defp parse_optional_ui_open(<<"<UI", ch, rest::binary>>, st)
       when ch in [?\s, ?\t, ?\n, ?\r, ?>] do
    {attrs, after_open} =
      if ch == ?> do
        {%{}, rest}
      else
        parse_ui_meta_attrs(rest, %{}, st.streaming?)
      end

    st = %{st | meta: attrs}
    {true, st, skip_ws_and_comments(after_open)}
  end

  defp parse_optional_ui_open(<<"<UI">>, st) do
    if st.streaming? do
      {true, st, <<>>}
    else
      fail!("code", "Unexpected EOF inside <UI> opening tag")
    end
  end

  defp parse_optional_ui_open(rest, st), do: {false, st, rest}

  defp parse_ui_meta_attrs(rest, acc, streaming?) do
    rest = skip_ws(rest)

    case rest do
      <<">", after_gt::binary>> ->
        {acc, after_gt}

      <<"/>", after_sc::binary>> ->
        if streaming? do
          {acc, after_sc}
        else
          fail!("code", "<UI> wrapper cannot be self-closing")
        end

      <<>> ->
        if streaming? do
          {acc, <<>>}
        else
          fail!("code", "Unexpected EOF inside <UI> opening tag")
        end

      _ ->
        case read_attr_name(rest) do
          {:ok, name, after_name} ->
            after_name = skip_ws(after_name)

            case after_name do
              <<"=", after_eq::binary>> ->
                after_eq = skip_ws(after_eq)

                case parse_static_attr_string(after_eq, streaming?) do
                  {:ok, val, after_val} ->
                    acc =
                      if name in ~w(title icon source observedAt summary) do
                        Map.put(acc, name, val)
                      else
                        if streaming? do
                          acc
                        else
                          fail!("code", "Unsupported <UI> attribute `#{name}`")
                        end
                      end

                    parse_ui_meta_attrs(after_val, acc, streaming?)

                  :eof_streaming ->
                    {acc, <<>>}
                end

              _ ->
                if streaming? do
                  {acc, <<>>}
                else
                  fail!("code", "Expected `=` after <UI> attribute `#{name}`")
                end
            end

          :error ->
            if streaming? do
              {acc, <<>>}
            else
              fail!("code", "Unexpected token in <UI> opening tag")
            end
        end
    end
  end

  defp parse_static_attr_string(<<q, rest::binary>>, streaming?) when q in [?", ?'] do
    case read_string_body(rest, q, streaming?) do
      {:ok, val, after_str} -> {:ok, val, after_str}
      :eof_streaming -> :eof_streaming
    end
  end

  defp parse_static_attr_string(<<"{", rest::binary>>, streaming?) do
    rest = skip_ws(rest)

    case rest do
      <<q, body::binary>> when q in [?", ?'] ->
        case read_string_body(body, q, streaming?) do
          {:ok, val, after_str} ->
            case skip_ws(after_str) do
              <<"}", after_brace::binary>> -> {:ok, val, after_brace}
              _ when streaming? -> :eof_streaming
              _ -> fail!("code", "Expected `}` closing <UI> attribute")
            end

          :eof_streaming ->
            :eof_streaming
        end

      _ when streaming? ->
        :eof_streaming

      _ ->
        fail!("code", "<UI> metadata attributes must be string literals")
    end
  end

  defp parse_static_attr_string(_rest, true), do: :eof_streaming

  defp parse_static_attr_string(_rest, false) do
    fail!("code", "<UI> metadata attributes must be string literals")
  end

  defp parse_ui_close(rest, st) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<"</UI", after_name::binary>> ->
        after_name = skip_ws(after_name)

        case after_name do
          <<">", trailing::binary>> ->
            st = %{st | closed_ui_wrapper?: true}
            check_trailing_eof(trailing, st)

          _ when st.streaming? ->
            {st, <<>>}

          _ ->
            fail!("code", "Malformed </UI> closing tag")
        end

      <<>> when st.streaming? ->
        {st, <<>>}

      _ when st.streaming? ->
        {st, <<>>}

      _ ->
        fail!("code", "Missing </UI> closing tag or unexpected trailing content")
    end
  end

  defp check_trailing_eof(rest, st) do
    rest = skip_ws_and_comments(rest)
    # Allow optional trailing semicolon
    rest =
      case rest do
        <<";", r::binary>> -> skip_ws_and_comments(r)
        r -> r
      end

    cond do
      rest == <<>> -> {st, <<>>}
      st.streaming? -> {st, <<>>}
      true -> fail!("code", "Unexpected trailing content after root JSX element")
    end
  end

  defp skip_optional_return(rest) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<"return", ch, after_ret::binary>> when ch in [?\s, ?\t, ?\n, ?\r, ?(] ->
        if ch == ?( do
          {true, skip_ws_and_comments(after_ret)}
        else
          after_ret = skip_ws_and_comments(after_ret)

          case after_ret do
            <<"(", inner::binary>> -> {true, skip_ws_and_comments(inner)}
            _ -> {false, after_ret}
          end
        end

      _ ->
        {false, rest}
    end
  end

  # ============================================================================
  # Top-level Declarations: const data = useData(...), useState, useClock, const x = expr
  # ============================================================================

  defp parse_top_decls(rest, st) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<"const", ch, after_kw::binary>> when ch in [?\s, ?\t, ?\n, ?\r] ->
        case parse_const_decl(skip_ws_and_comments(after_kw), st) do
          {:ok, st, next_rest} ->
            next_rest = skip_optional_semi(next_rest)
            parse_top_decls(next_rest, st)

          :eof_streaming ->
            {st, <<>>}
        end

      _ ->
        {st, rest}
    end
  end

  defp skip_optional_semi(rest) do
    case skip_ws_and_comments(rest) do
      <<";", r::binary>> -> r
      r -> r
    end
  end

  defp parse_const_decl(<<"[", rest::binary>>, st) do
    # const [slot, setSlot] = useState(init, opts?)
    rest = skip_ws_and_comments(rest)

    with {:ok, slot_var, r1} <- read_ident_or_stream(rest, st.streaming?),
         {:ok, r2} <- expect_char_or_stream(skip_ws_and_comments(r1), ?,, st.streaming?),
         {:ok, setter_var, r3} <- read_ident_or_stream(skip_ws_and_comments(r2), st.streaming?),
         {:ok, r4} <- expect_char_or_stream(skip_ws_and_comments(r3), ?], st.streaming?),
         {:ok, r5} <- expect_char_or_stream(skip_ws_and_comments(r4), ?=, st.streaming?),
         {:ok, fn_name, r6} <- read_ident_or_stream(skip_ws_and_comments(r5), st.streaming?),
         {:ok, r7} <- expect_char_or_stream(skip_ws_and_comments(r6), ?(, st.streaming?) do
      if fn_name != "useState" do
        if st.streaming?,
          do: :eof_streaming,
          else: fail!("code", "Array destructuring is only supported for useState(...)")
      else
        check_valid_state_key!(slot_var)
        check_not_redeclared!(st, slot_var)
        check_not_redeclared!(st, setter_var)

        if map_size(st.state_slots) >= @max_state_keys do
          fail!("state", "Exceeds maximum of #{@max_state_keys} state slots")
        end

        case parse_use_state_args(skip_ws_and_comments(r7), st.streaming?) do
          {:ok, init_val, persist?, after_call} ->
            slot_type = infer_slot_type(init_val)

            slot = %{
              "type" => slot_type,
              "init" => init_val,
              "persist" => persist?
            }

            st = %{
              st
              | state_slots: Map.put(st.state_slots, slot_var, slot),
                state_vars: Map.put(st.state_vars, slot_var, slot_type),
                setter_vars: Map.put(st.setter_vars, setter_var, slot_var),
                declared_vars: st.declared_vars |> MapSet.put(slot_var) |> MapSet.put(setter_var)
            }

            {:ok, st, after_call}

          :eof_streaming ->
            :eof_streaming
        end
      end
    end
  end

  defp parse_const_decl(rest, st) do
    with {:ok, var_name, r1} <- read_ident_or_stream(rest, st.streaming?),
         {:ok, r2} <- expect_char_or_stream(skip_ws_and_comments(r1), ?=, st.streaming?) do
      check_not_redeclared!(st, var_name)
      rhs = skip_ws_and_comments(r2)

      cond do
        match?(<<"useData", ch, _::binary>> when ch in [?(, ?\s, ?\t, ?\n, ?\r], rhs) ->
          <<"useData", after_name::binary>> = rhs

          with {:ok, r3} <-
                 expect_char_or_stream(skip_ws_and_comments(after_name), ?(, st.streaming?) do
            r3 = skip_ws_and_comments(r3)

            case r3 do
              <<")", after_call::binary>> ->
                # Zero-arg useData()
                data = if is_map(st.ext_data), do: st.ext_data, else: %{}

                st = %{
                  st
                  | data_var: var_name,
                    data: data,
                    declared_vars: MapSet.put(st.declared_vars, var_name)
                }

                {:ok, st, after_call}

              _ ->
                case parse_static_json(r3, st.streaming?, 0) do
                  {:ok, inline_data, after_val} ->
                    case expect_char_or_stream(skip_ws_and_comments(after_val), ?), st.streaming?) do
                      {:ok, after_call} ->
                        if not is_map(inline_data) do
                          fail!("data", "useData(...) default value must be a JSON object")
                        end

                        if contains_forbidden_key?(inline_data) do
                          fail!("data", "useData(...) contains forbidden prototype key")
                        end

                        merged =
                          if is_map(st.ext_data),
                            do: Map.merge(inline_data, st.ext_data),
                            else: inline_data

                        st = %{
                          st
                          | data_var: var_name,
                            data: merged,
                            declared_vars: MapSet.put(st.declared_vars, var_name)
                        }

                        {:ok, st, after_call}

                      :eof_streaming ->
                        :eof_streaming
                    end

                  :eof_streaming ->
                    :eof_streaming
                end
            end
          end

        match?(<<"useClock", ch, _::binary>> when ch in [?(, ?\s, ?\t, ?\n, ?\r], rhs) ->
          <<"useClock", after_name::binary>> = rhs

          with {:ok, r3} <-
                 expect_char_or_stream(skip_ws_and_comments(after_name), ?(, st.streaming?) do
            case parse_static_json(skip_ws_and_comments(r3), st.streaming?, 0) do
              {:ok, mode, after_val} ->
                case expect_char_or_stream(skip_ws_and_comments(after_val), ?), st.streaming?) do
                  {:ok, after_call} ->
                    unless mode in ["1s", "1m", "none"] do
                      fail!("clock", "useClock mode must be \"1s\", \"1m\", or \"none\"")
                    end

                    next_clock = upgrade_clock(st.clock, mode)

                    st = %{
                      st
                      | clock: next_clock,
                        clock_var: var_name,
                        declared_vars: MapSet.put(st.declared_vars, var_name)
                    }

                    {:ok, st, after_call}

                  :eof_streaming ->
                    :eof_streaming
                end

              :eof_streaming ->
                :eof_streaming
            end
          end

        true ->
          # Acyclic derived const: const x = <expr>
          case parse_expr(rhs, st, 0) do
            {:ok, expr, st, after_expr} ->
              {expr_id, st} = push_expr(st, expr)

              st = %{
                st
                | derived_vars: Map.put(st.derived_vars, var_name, expr_id),
                  declared_vars: MapSet.put(st.declared_vars, var_name)
              }

              {:ok, st, after_expr}

            :eof_streaming ->
              :eof_streaming
          end
      end
    end
  end

  defp parse_use_state_args(rest, streaming?) do
    case parse_static_json(rest, streaming?, 0) do
      {:ok, init_val, after_init} ->
        if contains_forbidden_key?(init_val) do
          fail!("state", "useState initial value contains forbidden prototype key")
        end

        after_init = skip_ws_and_comments(after_init)

        case after_init do
          <<")", after_call::binary>> ->
            {:ok, init_val, true, after_call}

          <<",", after_comma::binary>> ->
            case parse_static_json(skip_ws_and_comments(after_comma), streaming?, 0) do
              {:ok, opts_map, after_opts} when is_map(opts_map) ->
                case expect_char_or_stream(skip_ws_and_comments(after_opts), ?), streaming?) do
                  {:ok, after_call} ->
                    persist? = Map.get(opts_map, "persist", true) != false
                    {:ok, init_val, persist?, after_call}

                  :eof_streaming ->
                    :eof_streaming
                end

              {:ok, _other, _after_opts} ->
                if streaming?,
                  do: :eof_streaming,
                  else: fail!("state", "useState options must be an object")

              :eof_streaming ->
                :eof_streaming
            end

          _ when streaming? ->
            :eof_streaming

          _ ->
            fail!("state", "Expected `)` or `,` in useState(...)")
        end

      :eof_streaming ->
        :eof_streaming
    end
  end

  defp upgrade_clock("1s", _), do: "1s"
  defp upgrade_clock(_, "1s"), do: "1s"
  defp upgrade_clock("1m", _), do: "1m"
  defp upgrade_clock(_, "1m"), do: "1m"
  defp upgrade_clock(_, _), do: "none"

  defp infer_slot_type(v) when is_binary(v), do: "string"
  defp infer_slot_type(v) when is_number(v), do: "number"
  defp infer_slot_type(v) when is_boolean(v), do: "boolean"
  defp infer_slot_type(v) when is_list(v), do: "array"
  defp infer_slot_type(v) when is_map(v), do: "object"
  defp infer_slot_type(nil), do: "string"

  defp check_valid_state_key!(key) do
    if MapSet.member?(@forbidden_keys, key) or not Regex.match?(@state_key_re, key) do
      fail!("state", "Invalid state key `#{key}`")
    end
  end

  defp check_not_redeclared!(st, name) do
    if MapSet.member?(st.declared_vars, name) do
      fail!("code", "Duplicate declaration of `#{name}`")
    end
  end

  # ============================================================================
  # Static JSON / JS-Object-Literal Parser (for useData, useState, static props)
  # ============================================================================

  defp parse_static_json(rest, streaming?, depth) do
    if depth > @max_depth do
      fail!("code", "Static literal exceeds maximum nesting depth")
    end

    rest = skip_ws_and_comments(rest)

    case rest do
      <<>> when streaming? ->
        :eof_streaming

      <<q, body::binary>> when q in [?", ?'] ->
        read_string_body(body, q, streaming?)

      <<"true", after_v::binary>> ->
        if ident_cont_next?(after_v),
          do: fail_or_stream(streaming?, "code", "Unexpected identifier"),
          else: {:ok, true, after_v}

      <<"false", after_v::binary>> ->
        if ident_cont_next?(after_v),
          do: fail_or_stream(streaming?, "code", "Unexpected identifier"),
          else: {:ok, false, after_v}

      <<"null", after_v::binary>> ->
        if ident_cont_next?(after_v),
          do: fail_or_stream(streaming?, "code", "Unexpected identifier"),
          else: {:ok, nil, after_v}

      <<"[", inner::binary>> ->
        parse_static_array(inner, [], streaming?, depth + 1)

      <<"{", inner::binary>> ->
        parse_static_object(inner, %{}, streaming?, depth + 1)

      <<ch, _::binary>> when ch in ?0..?9 or ch == ?- ->
        read_number(rest, streaming?)

      _ ->
        fail_or_stream(streaming?, "code", "Expected a static JSON literal")
    end
  end

  defp parse_static_array(rest, acc, streaming?, depth) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<"]", after_arr::binary>> ->
        {:ok, Enum.reverse(acc), after_arr}

      <<>> when streaming? ->
        :eof_streaming

      _ ->
        case parse_static_json(rest, streaming?, depth) do
          {:ok, item, after_item} ->
            after_item = skip_ws_and_comments(after_item)

            case after_item do
              <<",", next::binary>> -> parse_static_array(next, [item | acc], streaming?, depth)
              <<"]", after_arr::binary>> -> {:ok, Enum.reverse([item | acc]), after_arr}
              <<>> when streaming? -> :eof_streaming
              _ -> fail_or_stream(streaming?, "code", "Expected `,` or `]` in array literal")
            end

          :eof_streaming ->
            :eof_streaming
        end
    end
  end

  defp parse_static_object(rest, acc, streaming?, depth) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<"}", after_obj::binary>> ->
        {:ok, acc, after_obj}

      <<>> when streaming? ->
        :eof_streaming

      _ ->
        with {:ok, key, after_key} <- read_object_key(rest, streaming?),
             {:ok, after_colon} <-
               expect_char_or_stream(skip_ws_and_comments(after_key), ?:, streaming?),
             {:ok, val, after_val} <- parse_static_json(after_colon, streaming?, depth) do
          if MapSet.member?(@forbidden_keys, key) do
            fail!("code", "Forbidden object key `#{key}`")
          end

          acc = Map.put(acc, key, val)
          after_val = skip_ws_and_comments(after_val)

          case after_val do
            <<",", next::binary>> -> parse_static_object(next, acc, streaming?, depth)
            <<"}", after_obj::binary>> -> {:ok, acc, after_obj}
            <<>> when streaming? -> :eof_streaming
            _ -> fail_or_stream(streaming?, "code", "Expected `,` or `}` in object literal")
          end
        end
    end
  end

  defp read_object_key(<<q, body::binary>>, streaming?) when q in [?", ?'] do
    read_string_body(body, q, streaming?)
  end

  defp read_object_key(rest, streaming?) do
    read_ident_or_stream(rest, streaming?)
  end

  # ============================================================================
  # JSX Element Tree Parser
  # ============================================================================

  defp parse_root_element(rest, st, _has_ui_wrapper?, has_return_paren?) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<>> when st.streaming? ->
        {:streaming_empty, st}

      <<"</UI", _::binary>> when st.streaming? ->
        {:streaming_empty, st}

      <<"<", _::binary>> ->
        case parse_jsx_node(rest, st, 0) do
          {:ok, node_idx, st, after_node} ->
            after_node =
              if has_return_paren? do
                case skip_ws_and_comments(after_node) do
                  <<")", r::binary>> ->
                    r

                  _ when st.streaming? ->
                    <<>>

                  _ ->
                    fail!("code", "Expected `)` closing `return (` expression")
                end
              else
                after_node
              end

            after_node =
              case skip_ws_and_comments(after_node) do
                <<";", r::binary>> -> r
                r -> r
              end

            {:ok, node_idx, st, after_node}

          :eof_streaming ->
            {:streaming_empty, st}
        end

      _ ->
        if st.streaming? do
          {:streaming_empty, st}
        else
          fail!("code", "Expected root JSX component element (e.g. <Surface> or <Stack>)")
        end
    end
  end

  defp parse_jsx_node(<<"<", rest::binary>>, st, depth) do
    if depth > @max_depth do
      fail!("nodes", "Component tree exceeds maximum depth of #{@max_depth}")
    end

    case read_ident(rest) do
      {:ok, tag, after_tag} ->
        cond do
          tag == "Svg" ->
            parse_svg_element(after_tag, st, depth)

          MapSet.member?(@valid_node_kinds, tag) ->
            parse_standard_element(tag, after_tag, st, depth)

          st.streaming? and after_tag == <<>> ->
            :eof_streaming

          true ->
            fail!(
              "nodes",
              "Unsupported component `<#{tag}>` (0 raw HTML/CSS allowed)",
              "Use only whitelisted L1 components such as Surface, Stack, Row, Text, Metric, List, Button"
            )
        end

      :error ->
        if st.streaming?,
          do: :eof_streaming,
          else: fail!("code", "Expected JSX tag name after `<`")
    end
  end

  defp parse_jsx_node(<<>>, st, _depth) do
    if st.streaming?,
      do: :eof_streaming,
      else: fail!("code", "Unexpected EOF where JSX element was expected")
  end

  defp parse_jsx_node(_other, st, _depth) do
    if st.streaming?,
      do: :eof_streaming,
      else: fail!("code", "Expected JSX element starting with `<`")
  end

  defp parse_standard_element(tag, rest, st, depth) do
    case parse_jsx_attrs(rest, tag, %{}, %{}, st, depth) do
      {:ok, attrs, specials, self_closing?, st, after_open} ->
        if self_closing? do
          build_node(tag, attrs, specials, [], nil, st)
          |> then(fn {idx, st} -> {:ok, idx, st, after_open} end)
        else
          case parse_jsx_children(after_open, tag, st, depth + 1) do
            {:ok, children_spec, st, after_close} ->
              {idx, st} =
                build_node(tag, attrs, specials, children_spec.children, children_spec, st)

              {:ok, idx, st, after_close}

            :eof_streaming ->
              {idx, st} = build_node(tag, attrs, specials, [], nil, st)
              {:ok, idx, st, <<>>}
          end
        end

      :eof_streaming ->
        :eof_streaming
    end
  end

  defp build_node(tag, attrs, specials, child_indices, children_spec, st) do
    # Normalize Grid `columns` -> `cols`
    attrs =
      if tag == "Grid" and Map.has_key?(attrs, "columns") and not Map.has_key?(attrs, "cols") do
        attrs |> Map.put("cols", Map.get(attrs, "columns")) |> Map.delete("columns")
      else
        attrs
      end

    # Text / Button / Badge text children -> props.text / props.label
    {attrs, child_indices, st} =
      case {tag, children_spec} do
        {"Text", %{text_parts: parts}} when parts != [] ->
          case trim_outer_text_parts(parts) do
            [] ->
              {attrs, [], st}

            trimmed_parts ->
              {text_val, st} = fold_text_parts(trimmed_parts, st)
              {Map.put_new(attrs, "text", text_val), [], st}
          end

        {"Button", %{text_parts: parts}} when parts != [] ->
          case trim_outer_text_parts(parts) do
            [] ->
              {attrs, [], st}

            trimmed_parts ->
              {label_val, st} = fold_text_parts(trimmed_parts, st)
              {Map.put_new(attrs, "label", label_val), [], st}
          end

        {"Badge", %{text_parts: parts}} when parts != [] ->
          case trim_outer_text_parts(parts) do
            [] ->
              {attrs, [], st}

            trimmed_parts ->
              {label_val, st} = fold_text_parts(trimmed_parts, st)
              {Map.put_new(attrs, "label", label_val), [], st}
          end

        _ ->
          {attrs, child_indices, st}
      end

    # Validate Grid cols 1..8
    if tag == "Grid" do
      case Map.get(attrs, "cols") do
        nil -> :ok
        c when is_integer(c) and c >= 1 and c <= 8 -> :ok
        _ -> fail!("props", "Grid `cols` must be an integer between 1 and 8")
      end
    end

    # Validate static URLs on LinkCard and Media
    validate_node_urls!(tag, attrs, st.streaming?)

    # Validate per-component prop whitelist
    allowed = Map.fetch!(@allowed_props, tag)

    Enum.each(Map.keys(attrs), fn k ->
      unless MapSet.member?(allowed, k) do
        if not st.streaming? do
          fail!("props", "Unsupported prop `#{k}` on `<#{tag}>`")
        end
      end
    end)

    attrs = Map.take(attrs, MapSet.to_list(allowed))

    each =
      case {specials[:each_expr], children_spec && children_spec[:each]} do
        {list_expr_id, %{templateNode: tpl_idx}} when is_integer(list_expr_id) ->
          %{"listExpr" => list_expr_id, "templateNode" => tpl_idx}

        {_, %{listExpr: list_expr_id, templateNode: tpl_idx}} ->
          %{"listExpr" => list_expr_id, "templateNode" => tpl_idx}

        _ ->
          nil
      end

    node =
      %{"type" => tag}
      |> maybe_put("when", specials[:when])
      |> maybe_put("props", if(map_size(attrs) > 0, do: attrs, else: nil))
      |> maybe_put(
        "children",
        if(child_indices != [] and is_nil(each), do: child_indices, else: nil)
      )
      |> maybe_put("each", each)
      |> maybe_put("onPress", specials[:onPress])
      |> maybe_put("onChange", specials[:onChange])
      |> maybe_put("cases", specials[:cases])

    push_node(st, node)
  end

  defp trim_outer_text_parts(parts) do
    parts
    |> trim_leading_part()
    |> Enum.reverse()
    |> trim_trailing_part()
    |> Enum.reverse()
  end

  defp trim_leading_part([{:lit, s} | rest]) do
    t = String.trim_leading(s)
    if t == "", do: trim_leading_part(rest), else: [{:lit, t} | rest]
  end

  defp trim_leading_part(parts), do: parts

  defp trim_trailing_part([{:lit, s} | rest]) do
    t = String.trim_trailing(s)
    if t == "", do: trim_trailing_part(rest), else: [{:lit, t} | rest]
  end

  defp trim_trailing_part(parts), do: parts

  defp fold_text_parts([{:lit, s}], st), do: {s, st}

  defp fold_text_parts([{:expr, expr}], st) do
    {id, st} = push_expr(st, expr)
    {%{"$expr" => id}, st}
  end

  defp fold_text_parts(parts, st) do
    if Enum.all?(parts, &match?({:lit, _}, &1)) do
      {Enum.map_join(parts, fn {:lit, s} -> s end), st}
    else
      args =
        Enum.map(parts, fn
          {:lit, s} -> s
          {:expr, e} -> e
        end)

      {id, st} = push_expr(st, ["concat" | args])
      {%{"$expr" => id}, st}
    end
  end

  defp validate_node_urls!("LinkCard", attrs, streaming?) do
    case Map.get(attrs, "href") do
      nil ->
        :ok

      href when is_binary(href) ->
        unless safe_https_url?(href) or streaming? do
          fail!("props", "LinkCard `href` must be a safe https:// URL")
        end

      _ ->
        unless streaming? do
          fail!("props", "LinkCard `href` must be a static safe https:// URL string")
        end
    end

    for k <- ["favicon", "ogImage"] do
      case Map.get(attrs, k) do
        nil ->
          :ok

        v when is_binary(v) ->
          unless safe_https_url?(v) or streaming? do
            fail!(
              "props",
              "LinkCard `#{k}` must be a static safe https:// URL string"
            )
          end

        _ ->
          unless streaming? do
            fail!(
              "props",
              "LinkCard `#{k}` must be a static safe https:// URL string"
            )
          end
      end
    end
  end

  defp validate_node_urls!("Media", attrs, streaming?) do
    case Map.get(attrs, "src") do
      nil ->
        :ok

      src when is_binary(src) ->
        unless safe_media_src?(src) or streaming? do
          fail!("props", "Media `src` must be a safe https://, cas:, or same-origin media path")
        end

      _ ->
        unless streaming? do
          fail!("props", "Media `src` must be a static safe media URL string")
        end
    end
  end

  defp validate_node_urls!(_tag, _attrs, _streaming?), do: :ok

  # ============================================================================
  # JSX Attributes Parser
  # ============================================================================

  defp parse_jsx_attrs(rest, tag, attrs, specials, st, depth) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<"/>", after_sc::binary>> ->
        {:ok, attrs, specials, true, st, after_sc}

      <<">", after_gt::binary>> ->
        {:ok, attrs, specials, false, st, after_gt}

      <<>> ->
        if st.streaming?,
          do: :eof_streaming,
          else: fail!("code", "Unexpected EOF inside `<#{tag}>` opening tag")

      _ ->
        case read_attr_name(rest) do
          {:ok, name, after_name} ->
            after_name = skip_ws(after_name)

            case after_name do
              <<"=", after_eq::binary>> ->
                parse_jsx_attr_value(skip_ws(after_eq), tag, name, attrs, specials, st, depth)

              _ ->
                # Boolean shorthand prop: e.g. <Text bold muted>
                parse_jsx_attrs(after_name, tag, Map.put(attrs, name, true), specials, st, depth)
            end

          :error ->
            if st.streaming?,
              do: :eof_streaming,
              else: fail!("code", "Invalid attribute in `<#{tag}>`")
        end
    end
  end

  defp parse_jsx_attr_value(<<q, body::binary>>, tag, name, attrs, specials, st, depth)
       when q in [?", ?'] do
    case read_string_body(body, q, st.streaming?) do
      {:ok, val, after_str} ->
        if name in ["onPress", "onChange"] do
          fail!("props", "`#{name}` must be an arrow function handler, not a string")
        end

        parse_jsx_attrs(after_str, tag, Map.put(attrs, name, val), specials, st, depth)

      :eof_streaming ->
        :eof_streaming
    end
  end

  defp parse_jsx_attr_value(<<"{", inner::binary>>, tag, name, attrs, specials, st, depth) do
    inner = skip_ws_and_comments(inner)

    cond do
      # Match case prop: <Match regular={<... />} large={<... />} />
      tag == "Match" and name in @valid_match_keys ->
        case parse_jsx_node(inner, st, depth + 1) do
          {:ok, case_idx, st, after_node} ->
            case expect_char_or_stream(skip_ws_and_comments(after_node), ?}, st.streaming?) do
              {:ok, after_brace} ->
                cases = Map.put(specials[:cases] || %{}, name, case_idx)

                parse_jsx_attrs(
                  after_brace,
                  tag,
                  attrs,
                  Map.put(specials, :cases, cases),
                  st,
                  depth
                )

              :eof_streaming ->
                :eof_streaming
            end

          :eof_streaming ->
            :eof_streaming
        end

      # Control state binding: bind={slotVar} or bind={"slotVar"}
      name == "bind" ->
        case parse_bind_attr_expr(inner, st) do
          {:ok, slot_key, after_brace} ->
            parse_jsx_attrs(
              after_brace,
              tag,
              Map.put(attrs, "bind", slot_key),
              specials,
              st,
              depth
            )

          :eof_streaming ->
            :eof_streaming
        end

      # Event handlers: onPress / onChange
      name in ["onPress", "onChange"] ->
        case parse_handler_fn(inner, st) do
          {:ok, handler_idx, st, after_fn} ->
            case expect_char_or_stream(skip_ws_and_comments(after_fn), ?}, st.streaming?) do
              {:ok, after_brace} ->
                key = if name == "onPress", do: :onPress, else: :onChange

                parse_jsx_attrs(
                  after_brace,
                  tag,
                  attrs,
                  Map.put(specials, key, handler_idx),
                  st,
                  depth
                )

              :eof_streaming ->
                :eof_streaming
            end

          :eof_streaming ->
            :eof_streaming
        end

      # Conditional rendering: when={expr}
      name == "when" ->
        case parse_expr(inner, st, 0) do
          {:ok, expr, st, after_expr} ->
            case expect_char_or_stream(skip_ws_and_comments(after_expr), ?}, st.streaming?) do
              {:ok, after_brace} ->
                {expr_id, st} = push_expr(st, expr)

                parse_jsx_attrs(
                  after_brace,
                  tag,
                  attrs,
                  Map.put(specials, :when, expr_id),
                  st,
                  depth
                )

              :eof_streaming ->
                :eof_streaming
            end

          :eof_streaming ->
            :eof_streaming
        end

      # List each={expr}
      tag == "List" and name == "each" ->
        case parse_expr(inner, st, 0) do
          {:ok, expr, st, after_expr} ->
            case expect_char_or_stream(skip_ws_and_comments(after_expr), ?}, st.streaming?) do
              {:ok, after_brace} ->
                {expr_id, st} = push_expr(st, expr)

                parse_jsx_attrs(
                  after_brace,
                  tag,
                  attrs,
                  Map.put(specials, :each_expr, expr_id),
                  st,
                  depth
                )

              :eof_streaming ->
                :eof_streaming
            end

          :eof_streaming ->
            :eof_streaming
        end

      # Static object or array prop (e.g. items={[...]}, options={[...]}, delta={{...}})
      match?(<<"[", _::binary>>, inner) or match?(<<"{", _::binary>>, inner) ->
        case parse_prop_container(inner, st, 0) do
          {:ok, val, st, after_val} ->
            case expect_char_or_stream(skip_ws_and_comments(after_val), ?}, st.streaming?) do
              {:ok, after_brace} ->
                parse_jsx_attrs(after_brace, tag, Map.put(attrs, name, val), specials, st, depth)

              :eof_streaming ->
                :eof_streaming
            end

          :eof_streaming ->
            :eof_streaming
        end

      # General expression prop (inline static literals directly; box dynamic exprs as {"$expr": id})
      true ->
        case parse_expr(inner, st, 0) do
          {:ok, expr, st, after_expr} ->
            case expect_char_or_stream(skip_ws_and_comments(after_expr), ?}, st.streaming?) do
              {:ok, after_brace} ->
                {prop_val, st} =
                  if static_primitive?(expr) do
                    {expr, st}
                  else
                    {id, st} = push_expr(st, expr)
                    {%{"$expr" => id}, st}
                  end

                parse_jsx_attrs(
                  after_brace,
                  tag,
                  Map.put(attrs, name, prop_val),
                  specials,
                  st,
                  depth
                )

              :eof_streaming ->
                :eof_streaming
            end

          :eof_streaming ->
            :eof_streaming
        end
    end
  end

  defp parse_jsx_attr_value(_rest, tag, name, _attrs, _specials, st, _depth) do
    if st.streaming?,
      do: :eof_streaming,
      else: fail!("code", "Invalid value for prop `#{name}` on `<#{tag}>`")
  end

  defp parse_bind_attr_expr(<<q, body::binary>>, st) when q in [?", ?'] do
    with {:ok, key, after_str} <- read_string_body(body, q, st.streaming?),
         {:ok, after_brace} <-
           expect_char_or_stream(skip_ws_and_comments(after_str), ?}, st.streaming?) do
      if not st.streaming? do
        check_valid_state_key!(key)

        unless Map.has_key?(st.state_vars, key) do
          fail!("props", "`bind` references undeclared state key `#{key}`")
        end
      end

      {:ok, key, after_brace}
    end
  end

  defp parse_bind_attr_expr(inner, st) do
    with {:ok, key, after_ident} <- read_ident_or_stream(inner, st.streaming?),
         {:ok, after_brace} <-
           expect_char_or_stream(skip_ws_and_comments(after_ident), ?}, st.streaming?) do
      if not st.streaming? do
        check_valid_state_key!(key)

        unless Map.has_key?(st.state_vars, key) do
          fail!("props", "`bind` references undeclared state key `#{key}`")
        end
      end

      {:ok, key, after_brace}
    end
  end

  defp static_primitive?(v) when is_nil(v) or is_boolean(v) or is_number(v) or is_binary(v),
    do: true

  defp static_primitive?(_), do: false

  # Parses arrays/objects inside prop values, allowing nested expressions inside object fields
  # (e.g. Kv items={[{ label: "CPU", value: data.cpu }]})
  defp parse_prop_container(<<"[", rest::binary>>, st, depth) do
    if depth > @max_depth, do: fail!("props", "Prop literal exceeds max depth")
    parse_prop_array(rest, [], st, depth + 1)
  end

  defp parse_prop_container(<<"{", rest::binary>>, st, depth) do
    if depth > @max_depth, do: fail!("props", "Prop literal exceeds max depth")
    parse_prop_object(rest, %{}, st, depth + 1)
  end

  defp parse_prop_array(rest, acc, st, depth) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<"]", after_arr::binary>> ->
        {:ok, Enum.reverse(acc), st, after_arr}

      <<>> when st.streaming? ->
        :eof_streaming

      _ ->
        case parse_prop_value_elem(rest, st, depth) do
          {:ok, elem, st, after_elem} ->
            case skip_ws_and_comments(after_elem) do
              <<",", next::binary>> -> parse_prop_array(next, [elem | acc], st, depth)
              <<"]", after_arr::binary>> -> {:ok, Enum.reverse([elem | acc]), st, after_arr}
              <<>> when st.streaming? -> :eof_streaming
              _ -> fail_or_stream(st.streaming?, "props", "Expected `,` or `]` in prop array")
            end

          :eof_streaming ->
            :eof_streaming
        end
    end
  end

  defp parse_prop_object(rest, acc, st, depth) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<"}", after_obj::binary>> ->
        {:ok, acc, st, after_obj}

      <<>> when st.streaming? ->
        :eof_streaming

      _ ->
        with {:ok, key, after_key} <- read_object_key(rest, st.streaming?),
             {:ok, after_colon} <-
               expect_char_or_stream(skip_ws_and_comments(after_key), ?:, st.streaming?),
             {:ok, val, st, after_val} <- parse_prop_value_elem(after_colon, st, depth) do
          if MapSet.member?(@forbidden_keys, key) do
            fail!("props", "Forbidden key `#{key}` in prop object")
          end

          acc = Map.put(acc, key, val)

          case skip_ws_and_comments(after_val) do
            <<",", next::binary>> -> parse_prop_object(next, acc, st, depth)
            <<"}", after_obj::binary>> -> {:ok, acc, st, after_obj}
            <<>> when st.streaming? -> :eof_streaming
            _ -> fail_or_stream(st.streaming?, "props", "Expected `,` or `}` in prop object")
          end
        end
    end
  end

  defp parse_prop_value_elem(rest, st, depth) do
    rest = skip_ws_and_comments(rest)

    cond do
      match?(<<"[", _::binary>>, rest) or match?(<<"{", _::binary>>, rest) ->
        parse_prop_container(rest, st, depth)

      true ->
        case parse_expr(rest, st, 0) do
          {:ok, expr, st, after_expr} ->
            if static_primitive?(expr) do
              {:ok, expr, st, after_expr}
            else
              {id, st} = push_expr(st, expr)
              {:ok, %{"$expr" => id}, st, after_expr}
            end

          :eof_streaming ->
            :eof_streaming
        end
    end
  end

  # ============================================================================
  # JSX Children Parser
  # ============================================================================

  defp parse_jsx_children(rest, parent_tag, st, depth) do
    parse_jsx_children_loop(rest, parent_tag, [], [], nil, st, depth)
  end

  defp parse_jsx_children_loop(
         rest,
         parent_tag,
         children_rev,
         text_parts_rev,
         each_spec,
         st,
         depth
       ) do
    case rest do
      <<>> ->
        if st.streaming? do
          {:ok,
           %{
             children: Enum.reverse(children_rev),
             text_parts: Enum.reverse(text_parts_rev),
             each: each_spec
           }, st, <<>>}
        else
          fail!("code", "Unclosed `<#{parent_tag}>` tag (expected `</#{parent_tag}>`)")
        end

      <<"</", after_slash::binary>> ->
        case read_ident(after_slash) do
          {:ok, close_tag, after_name} ->
            if close_tag == parent_tag do
              case skip_ws(after_name) do
                <<">", after_gt::binary>> ->
                  {:ok,
                   %{
                     children: Enum.reverse(children_rev),
                     text_parts: Enum.reverse(text_parts_rev),
                     each: each_spec
                   }, st, after_gt}

                _ when st.streaming? ->
                  {:ok,
                   %{
                     children: Enum.reverse(children_rev),
                     text_parts: Enum.reverse(text_parts_rev),
                     each: each_spec
                   }, st, <<>>}

                _ ->
                  fail!("code", "Expected `>` closing `</#{close_tag}>`")
              end
            else
              if st.streaming? do
                # Auto-close current tag without consuming outer closing tag
                {:ok,
                 %{
                   children: Enum.reverse(children_rev),
                   text_parts: Enum.reverse(text_parts_rev),
                   each: each_spec
                 }, st, rest}
              else
                fail!(
                  "code",
                  "Mismatched closing tag `</#{close_tag}>` (expected `</#{parent_tag}>`)"
                )
              end
            end

          :error ->
            if st.streaming? do
              {:ok,
               %{
                 children: Enum.reverse(children_rev),
                 text_parts: Enum.reverse(text_parts_rev),
                 each: each_spec
               }, st, <<>>}
            else
              fail!("code", "Malformed closing tag inside `<#{parent_tag}>`")
            end
        end

      <<"<", _::binary>> ->
        case parse_jsx_node(rest, st, depth) do
          {:ok, child_idx, st, after_child} ->
            parse_jsx_children_loop(
              after_child,
              parent_tag,
              [child_idx | children_rev],
              text_parts_rev,
              each_spec,
              st,
              depth
            )

          :eof_streaming ->
            {:ok,
             %{
               children: Enum.reverse(children_rev),
               text_parts: Enum.reverse(text_parts_rev),
               each: each_spec
             }, st, <<>>}
        end

      <<"{", inner::binary>> ->
        parse_jsx_brace_child(
          skip_ws_and_comments(inner),
          parent_tag,
          children_rev,
          text_parts_rev,
          each_spec,
          st,
          depth
        )

      _ ->
        {text_chunk, after_text} = read_jsx_text(rest)
        cleaned = normalize_jsx_text(text_chunk)

        cond do
          cleaned == "" ->
            parse_jsx_children_loop(
              after_text,
              parent_tag,
              children_rev,
              text_parts_rev,
              each_spec,
              st,
              depth
            )

          parent_tag in ["Text", "Button", "Badge"] ->
            parse_jsx_children_loop(
              after_text,
              parent_tag,
              children_rev,
              [{:lit, cleaned} | text_parts_rev],
              each_spec,
              st,
              depth
            )

          parent_tag in ["Surface", "Stack", "Row", "Inset", "Collapse", "Tab", "Grid"] ->
            trimmed = String.trim(cleaned)

            if trimmed == "" do
              parse_jsx_children_loop(
                after_text,
                parent_tag,
                children_rev,
                text_parts_rev,
                each_spec,
                st,
                depth
              )
            else
              {txt_idx, st} =
                push_node(st, %{"type" => "Text", "props" => %{"text" => trimmed}})

              parse_jsx_children_loop(
                after_text,
                parent_tag,
                [txt_idx | children_rev],
                text_parts_rev,
                each_spec,
                st,
                depth
              )
            end

          true ->
            parse_jsx_children_loop(
              after_text,
              parent_tag,
              children_rev,
              text_parts_rev,
              each_spec,
              st,
              depth
            )
        end
    end
  end

  defp parse_jsx_brace_child(
         inner,
         parent_tag,
         children_rev,
         text_parts_rev,
         each_spec,
         st,
         depth
       ) do
    cond do
      # Empty comment `{/* ... */}`
      match?(<<"}", _::binary>>, inner) ->
        <<"}", after_brace::binary>> = inner

        parse_jsx_children_loop(
          after_brace,
          parent_tag,
          children_rev,
          text_parts_rev,
          each_spec,
          st,
          depth
        )

      # List render-prop child: `<List each={...}>{(item, idx) => <Item ... />}</List>`
      parent_tag == "List" and looks_like_arrow_fn?(inner) ->
        case parse_jsx_lambda_template(inner, st, depth) do
          {:ok, tpl_idx, st, after_fn} ->
            case expect_char_or_stream(skip_ws_and_comments(after_fn), ?}, st.streaming?) do
              {:ok, after_brace} ->
                parse_jsx_children_loop(
                  after_brace,
                  parent_tag,
                  children_rev,
                  text_parts_rev,
                  %{templateNode: tpl_idx},
                  st,
                  depth
                )

              :eof_streaming ->
                {:ok,
                 %{
                   children: Enum.reverse(children_rev),
                   text_parts: Enum.reverse(text_parts_rev),
                   each: each_spec
                 }, st, <<>>}
            end

          :eof_streaming ->
            {:ok,
             %{
               children: Enum.reverse(children_rev),
               text_parts: Enum.reverse(text_parts_rev),
               each: each_spec
             }, st, <<>>}
        end

      # Text/Button/Badge inline expression child: `<Text>{expr}</Text>`
      parent_tag in ["Text", "Button", "Badge"] ->
        case parse_expr(inner, st, 0) do
          {:ok, expr, st, after_expr} ->
            case expect_char_or_stream(skip_ws_and_comments(after_expr), ?}, st.streaming?) do
              {:ok, after_brace} ->
                part = if is_binary(expr), do: {:lit, expr}, else: {:expr, expr}

                parse_jsx_children_loop(
                  after_brace,
                  parent_tag,
                  children_rev,
                  [part | text_parts_rev],
                  each_spec,
                  st,
                  depth
                )

              :eof_streaming ->
                {:ok,
                 %{
                   children: Enum.reverse(children_rev),
                   text_parts: Enum.reverse(text_parts_rev),
                   each: each_spec
                 }, st, <<>>}
            end

          :eof_streaming ->
            {:ok,
             %{
               children: Enum.reverse(children_rev),
               text_parts: Enum.reverse(text_parts_rev),
               each: each_spec
             }, st, <<>>}
        end

      # List `{items.map((item, idx) => <Item ... />)}` or conditional `{cond && <Node />}`
      true ->
        case parse_brace_structural_child(inner, parent_tag, st, depth) do
          {:ok, {:each, list_expr_id, tpl_idx}, st, after_brace} ->
            parse_jsx_children_loop(
              after_brace,
              parent_tag,
              children_rev,
              text_parts_rev,
              %{listExpr: list_expr_id, templateNode: tpl_idx},
              st,
              depth
            )

          {:ok, {:node, child_idx}, st, after_brace} ->
            parse_jsx_children_loop(
              after_brace,
              parent_tag,
              [child_idx | children_rev],
              text_parts_rev,
              each_spec,
              st,
              depth
            )

          :eof_streaming ->
            {:ok,
             %{
               children: Enum.reverse(children_rev),
               text_parts: Enum.reverse(text_parts_rev),
               each: each_spec
             }, st, <<>>}
        end
    end
  end

  # Supports `{expr.map((item, idx) => <Item ... />)}` inside `<List>` and `{cond && <Node />}`
  defp parse_brace_structural_child(inner, parent_tag, st, depth) do
    case parse_expr(inner, st, 0) do
      {:ok, expr, st, after_expr} ->
        after_expr = skip_ws_and_comments(after_expr)

        case after_expr do
          <<"&&", after_and::binary>> ->
            after_and = skip_ws_and_comments(after_and)
            # Optional parens around JSX
            {after_and, has_paren?} =
              case after_and do
                <<"(", r::binary>> -> {skip_ws_and_comments(r), true}
                r -> {r, false}
              end

            case parse_jsx_node(after_and, st, depth) do
              {:ok, child_idx, st, after_node} ->
                after_node =
                  if has_paren? do
                    case expect_char_or_stream(
                           skip_ws_and_comments(after_node),
                           ?),
                           st.streaming?
                         ) do
                      {:ok, r} -> r
                      :eof_streaming -> <<>>
                    end
                  else
                    after_node
                  end

                case expect_char_or_stream(skip_ws_and_comments(after_node), ?}, st.streaming?) do
                  {:ok, after_brace} ->
                    {when_id, st} = push_expr(st, expr)
                    st = attach_when_to_node(st, child_idx, when_id)
                    {:ok, {:node, child_idx}, st, after_brace}

                  :eof_streaming ->
                    :eof_streaming
                end

              :eof_streaming ->
                :eof_streaming
            end

          <<".map", after_map::binary>> when parent_tag == "List" ->
            with {:ok, r1} <-
                   expect_char_or_stream(skip_ws_and_comments(after_map), ?(, st.streaming?),
                 {:ok, tpl_idx, st, r2} <-
                   parse_jsx_lambda_template(skip_ws_and_comments(r1), st, depth),
                 {:ok, r3} <- expect_char_or_stream(skip_ws_and_comments(r2), ?), st.streaming?),
                 {:ok, after_brace} <-
                   expect_char_or_stream(skip_ws_and_comments(r3), ?}, st.streaming?) do
              {list_expr_id, st} = push_expr(st, expr)
              {:ok, {:each, list_expr_id, tpl_idx}, st, after_brace}
            end

          _ ->
            if st.streaming?,
              do: :eof_streaming,
              else: fail!("code", "Unsupported `{...}` expression child inside `<#{parent_tag}>`")
        end

      :eof_streaming ->
        :eof_streaming
    end
  end

  defp parse_jsx_lambda_template(rest, st, depth) do
    if st.lambda_item != nil do
      fail!("code", "Nested lambda callbacks are not supported in L1 JSX")
    end

    with {:ok, item_param, idx_param, after_arrow} <- parse_lambda_header(rest, st.streaming?) do
      after_arrow = skip_ws_and_comments(after_arrow)

      {after_arrow, has_paren?} =
        case after_arrow do
          <<"(", r::binary>> -> {skip_ws_and_comments(r), true}
          r -> {r, false}
        end

      scoped_st = %{st | lambda_item: item_param, lambda_index: idx_param}

      case parse_jsx_node(after_arrow, scoped_st, depth) do
        {:ok, tpl_idx, scoped_st, after_node} ->
          restored_st = %{scoped_st | lambda_item: nil, lambda_index: nil}

          if has_paren? do
            case expect_char_or_stream(skip_ws_and_comments(after_node), ?), st.streaming?) do
              {:ok, after_paren} -> {:ok, tpl_idx, restored_st, after_paren}
              :eof_streaming -> :eof_streaming
            end
          else
            {:ok, tpl_idx, restored_st, after_node}
          end

        :eof_streaming ->
          :eof_streaming
      end
    end
  end

  defp attach_when_to_node(st, node_idx, when_id) do
    # nodes_rev stores nodes in reverse order; index node_idx is at (node_count - 1 - node_idx)
    rev_pos = st.node_count - 1 - node_idx

    updated_rev =
      List.update_at(st.nodes_rev, rev_pos, fn node ->
        Map.put(node, "when", when_id)
      end)

    %{st | nodes_rev: updated_rev}
  end

  # ============================================================================
  # SVG Element & Shapes Parser (compiles directly into Svg.props.shapes)
  # ============================================================================

  defp parse_svg_element(rest, st, depth) do
    case parse_jsx_attrs(rest, "Svg", %{}, %{}, st, depth) do
      {:ok, attrs, specials, self_closing?, st, after_open} ->
        view_box = Map.get(attrs, "viewBox", "0 0 24 24")

        if not st.streaming? and not valid_view_box?(view_box) do
          fail!(
            "props",
            "Svg `viewBox` must be four numbers \"minX minY width height\" with positive width/height"
          )
        end

        {shapes, after_close} =
          if self_closing? do
            {[], after_open}
          else
            case parse_svg_children(after_open, "Svg", [], 0, 0, st.streaming?) do
              {:ok, parsed_shapes, _count, rest_after} -> {parsed_shapes, rest_after}
              :eof_streaming -> {[], <<>>}
            end
          end

        attrs =
          attrs
          |> Map.put("viewBox", view_box)
          |> Map.put("shapes", shapes)
          |> Map.take(~w(viewBox width height ariaLabel shapes))

        node =
          %{"type" => "Svg", "props" => attrs}
          |> maybe_put("when", specials[:when])

        {idx, st} = push_node(st, node)
        {:ok, idx, st, after_close}

      :eof_streaming ->
        :eof_streaming
    end
  end

  defp parse_svg_children(rest, parent_tag, acc, count, depth, streaming?) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<>> ->
        if streaming?,
          do: {:ok, Enum.reverse(acc), count, <<>>},
          else: fail!("svg", "Unclosed `<#{parent_tag}>` tag")

      <<"</", after_slash::binary>> ->
        case read_ident(after_slash) do
          {:ok, ^parent_tag, after_name} ->
            case skip_ws(after_name) do
              <<">", after_gt::binary>> -> {:ok, Enum.reverse(acc), count, after_gt}
              _ when streaming? -> {:ok, Enum.reverse(acc), count, <<>>}
              _ -> fail!("svg", "Expected `>` closing `</#{parent_tag}>`")
            end

          _ when streaming? ->
            {:ok, Enum.reverse(acc), count, <<>>}

          _ ->
            fail!("svg", "Mismatched closing tag inside `<#{parent_tag}>`")
        end

      <<"<", after_lt::binary>> ->
        if depth >= @max_svg_depth do
          fail!("svg", "SVG nesting depth exceeds #{@max_svg_depth}")
        end

        if count >= @max_svg_shapes do
          fail!("svg", "SVG exceeds maximum of #{@max_svg_shapes} shapes")
        end

        case read_ident(after_lt) do
          {:ok, tag, after_tag} ->
            cond do
              not MapSet.member?(@svg_shape_tags, tag) and streaming? and
                  String.trim(after_tag) == "" ->
                {:ok, Enum.reverse(acc), count, <<>>}

              not MapSet.member?(@svg_shape_tags, tag) ->
                fail!("svg", "Unsupported or forbidden SVG element `<#{tag}>`")

              true ->
                case parse_svg_shape_attrs(after_tag, %{}, streaming?) do
                  {:ok, s_attrs, self_closing?, after_open} ->
                    case {tag, self_closing?} do
                      {"G", false} ->
                        case parse_svg_children(
                               after_open,
                               "G",
                               [],
                               count + 1,
                               depth + 1,
                               streaming?
                             ) do
                          {:ok, kids, next_count, after_g} ->
                            shape = build_svg_shape("G", s_attrs, kids, nil, streaming?)

                            parse_svg_children(
                              after_g,
                              parent_tag,
                              [shape | acc],
                              next_count,
                              depth,
                              streaming?
                            )

                          :eof_streaming ->
                            {:ok, Enum.reverse(acc), count, <<>>}
                        end

                      {"G", true} ->
                        shape = build_svg_shape("G", s_attrs, [], nil, streaming?)

                        parse_svg_children(
                          after_open,
                          parent_tag,
                          [shape | acc],
                          count + 1,
                          depth,
                          streaming?
                        )

                      {"Text", false} ->
                        {txt, after_txt} = read_svg_text_body(after_open, streaming?)
                        shape = build_svg_shape("Text", s_attrs, nil, txt, streaming?)

                        parse_svg_children(
                          after_txt,
                          parent_tag,
                          [shape | acc],
                          count + 1,
                          depth,
                          streaming?
                        )

                      {_, true} ->
                        shape = build_svg_shape(tag, s_attrs, nil, nil, streaming?)

                        parse_svg_children(
                          after_open,
                          parent_tag,
                          [shape | acc],
                          count + 1,
                          depth,
                          streaming?
                        )

                      {_, false} ->
                        # Allow empty pair like <Path d="..." ></Path>
                        after_open = skip_ws(after_open)

                        case after_open do
                          <<"</", close_rest::binary>> ->
                            case read_ident(close_rest) do
                              {:ok, ^tag, after_cn} ->
                                case skip_ws(after_cn) do
                                  <<">", after_gt::binary>> ->
                                    shape = build_svg_shape(tag, s_attrs, nil, nil, streaming?)

                                    parse_svg_children(
                                      after_gt,
                                      parent_tag,
                                      [shape | acc],
                                      count + 1,
                                      depth,
                                      streaming?
                                    )

                                  _ when streaming? ->
                                    {:ok, Enum.reverse(acc), count, <<>>}

                                  _ ->
                                    fail!("svg", "Malformed closing tag `</#{tag}>`")
                                end

                              _ when streaming? ->
                                {:ok, Enum.reverse(acc), count, <<>>}

                              _ ->
                                fail!("svg", "Unexpected children inside `<#{tag}>`")
                            end

                          _ when streaming? ->
                            {:ok, Enum.reverse(acc), count, <<>>}

                          _ ->
                            fail!("svg", "SVG `<#{tag}>` must be self-closing")
                        end
                    end

                  :eof_streaming ->
                    {:ok, Enum.reverse(acc), count, <<>>}
                end
            end

          :error ->
            if streaming?,
              do: {:ok, Enum.reverse(acc), count, <<>>},
              else: fail!("svg", "Expected SVG shape tag")
        end

      _ ->
        if streaming?,
          do: {:ok, Enum.reverse(acc), count, <<>>},
          else: fail!("svg", "Unexpected content inside `<#{parent_tag}>`")
    end
  end

  defp read_svg_text_body(rest, streaming?) do
    {txt, after_txt} = read_jsx_text(rest)

    case after_txt do
      <<"</Text", after_name::binary>> ->
        case skip_ws(after_name) do
          <<">", after_gt::binary>> -> {String.trim(txt), after_gt}
          _ when streaming? -> {String.trim(txt), <<>>}
          _ -> fail!("svg", "Expected `>` closing `</Text>`")
        end

      _ when streaming? ->
        {String.trim(txt), <<>>}

      _ ->
        fail!("svg", "Expected `</Text>` inside `<Svg>`")
    end
  end

  defp parse_svg_shape_attrs(rest, acc, streaming?) do
    rest = skip_ws(rest)

    case rest do
      <<"/>", after_sc::binary>> ->
        {:ok, acc, true, after_sc}

      <<">", after_gt::binary>> ->
        {:ok, acc, false, after_gt}

      <<>> ->
        if streaming?,
          do: :eof_streaming,
          else: fail!("svg", "Unexpected EOF in SVG shape attributes")

      _ ->
        case read_attr_name(rest) do
          {:ok, name, after_name} ->
            after_name = skip_ws(after_name)

            case after_name do
              <<"=", after_eq::binary>> ->
                after_eq = skip_ws(after_eq)

                case after_eq do
                  <<q, body::binary>> when q in [?", ?'] ->
                    case read_string_body(body, q, streaming?) do
                      {:ok, val, after_str} ->
                        parse_svg_shape_attrs(after_str, Map.put(acc, name, val), streaming?)

                      :eof_streaming ->
                        :eof_streaming
                    end

                  <<"{", inner::binary>> ->
                    case parse_static_json(inner, streaming?, 0) do
                      {:ok, val, after_val} ->
                        case expect_char_or_stream(skip_ws(after_val), ?}, streaming?) do
                          {:ok, after_brace} ->
                            parse_svg_shape_attrs(
                              after_brace,
                              Map.put(acc, name, val),
                              streaming?
                            )

                          :eof_streaming ->
                            :eof_streaming
                        end

                      :eof_streaming ->
                        :eof_streaming
                    end

                  _ when streaming? ->
                    :eof_streaming

                  _ ->
                    fail!("svg", "SVG attribute `#{name}` must be a static literal")
                end

              _ ->
                parse_svg_shape_attrs(after_name, Map.put(acc, name, true), streaming?)
            end

          :error ->
            if streaming?, do: :eof_streaming, else: fail!("svg", "Invalid SVG attribute")
        end
    end
  end

  defp build_svg_shape(tag, attrs, kids, text_body, streaming?) do
    # Normalize numeric string attributes (e.g. cx="12") to numbers
    shape =
      %{"type" => tag}
      |> put_svg_style_attrs(attrs)
      |> put_svg_geom_attrs(tag, attrs, kids, text_body)

    if not streaming? and not safe_svg_shape?(shape) do
      fail!("svg", "Unsafe or invalid SVG `<#{tag}>` shape attributes")
    end

    shape
  end

  defp put_svg_style_attrs(shape, attrs) do
    shape
    |> maybe_put("fill", attrs["fill"])
    |> maybe_put("stroke", attrs["stroke"])
    |> maybe_put("darkFill", attrs["darkFill"])
    |> maybe_put("darkStroke", attrs["darkStroke"])
    |> maybe_put("fillRule", attrs["fillRule"])
    |> maybe_put("strokeWidth", to_opt_number(attrs["strokeWidth"]))
    |> maybe_put("strokeLinecap", attrs["strokeLinecap"])
    |> maybe_put("strokeLinejoin", attrs["strokeLinejoin"])
    |> maybe_put("strokeDasharray", attrs["strokeDasharray"])
    |> maybe_put("opacity", to_opt_number(attrs["opacity"]))
  end

  defp put_svg_geom_attrs(shape, "G", attrs, kids, _txt) do
    shape
    |> maybe_put("transform", attrs["transform"])
    |> Map.put("children", kids || [])
  end

  defp put_svg_geom_attrs(shape, "Path", attrs, _kids, _txt),
    do: maybe_put(shape, "d", attrs["d"])

  defp put_svg_geom_attrs(shape, "Circle", attrs, _kids, _txt) do
    shape
    |> maybe_put("cx", to_opt_number(attrs["cx"]))
    |> maybe_put("cy", to_opt_number(attrs["cy"]))
    |> maybe_put("r", to_opt_number(attrs["r"]))
  end

  defp put_svg_geom_attrs(shape, "Rect", attrs, _kids, _txt) do
    shape
    |> maybe_put("x", to_opt_number(attrs["x"]))
    |> maybe_put("y", to_opt_number(attrs["y"]))
    |> maybe_put("width", to_opt_number(attrs["width"]))
    |> maybe_put("height", to_opt_number(attrs["height"]))
    |> maybe_put("rx", to_opt_number(attrs["rx"]))
    |> maybe_put("ry", to_opt_number(attrs["ry"]))
  end

  defp put_svg_geom_attrs(shape, "Line", attrs, _kids, _txt) do
    shape
    |> maybe_put("x1", to_opt_number(attrs["x1"]))
    |> maybe_put("y1", to_opt_number(attrs["y1"]))
    |> maybe_put("x2", to_opt_number(attrs["x2"]))
    |> maybe_put("y2", to_opt_number(attrs["y2"]))
  end

  defp put_svg_geom_attrs(shape, tag, attrs, _kids, _txt) when tag in ["Polyline", "Polygon"],
    do: maybe_put(shape, "points", attrs["points"])

  defp put_svg_geom_attrs(shape, "Text", attrs, _kids, txt) do
    shape
    |> maybe_put("x", to_opt_number(attrs["x"]))
    |> maybe_put("y", to_opt_number(attrs["y"]))
    |> maybe_put("text", attrs["text"] || txt || "")
    |> maybe_put("anchor", attrs["anchor"])
    |> maybe_put("size", to_opt_number(attrs["size"]))
  end

  defp to_opt_number(nil), do: nil
  defp to_opt_number(n) when is_number(n), do: n

  defp to_opt_number(s) when is_binary(s) do
    case Float.parse(String.trim(s)) do
      {f, ""} -> if trunc(f) == f, do: trunc(f), else: f
      _ -> s
    end
  end

  defp to_opt_number(other), do: other

  # ============================================================================
  # Expression Parser (Pratt / Precedence Climbing, O(N) chained member access)
  # ============================================================================

  defp parse_expr(rest, st, depth) do
    if depth > @max_expr_depth do
      fail!("exprs", "Expression exceeds maximum nesting depth of #{@max_expr_depth}")
    end

    parse_ternary(rest, st, depth)
  end

  defp parse_ternary(rest, st, depth) do
    case parse_binary(rest, st, 1, depth) do
      {:ok, cond_expr, st, after_cond} ->
        case skip_ws_and_comments(after_cond) do
          <<"?", after_q::binary>> ->
            with {:ok, then_expr, st, after_then} <- parse_expr(after_q, st, depth + 1),
                 {:ok, after_colon} <-
                   expect_char_or_stream(skip_ws_and_comments(after_then), ?:, st.streaming?),
                 {:ok, else_expr, st, after_else} <- parse_expr(after_colon, st, depth + 1) do
              {:ok, ["if", cond_expr, then_expr, else_expr], st, after_else}
            end

          _ ->
            {:ok, cond_expr, st, after_cond}
        end

      :eof_streaming ->
        :eof_streaming
    end
  end

  defp parse_binary(rest, st, min_prec, depth) do
    case parse_unary(rest, st, depth) do
      {:ok, lhs, st, after_lhs} ->
        parse_binary_rhs(after_lhs, lhs, st, min_prec, depth)

      :eof_streaming ->
        :eof_streaming
    end
  end

  defp parse_binary_rhs(rest, lhs, st, min_prec, depth) do
    if depth > @max_expr_depth do
      fail!("exprs", "Expression exceeds maximum nesting depth of #{@max_expr_depth}")
    end

    rest_ws = skip_ws_and_comments(rest)

    case peek_binary_op(rest_ws) do
      {:ok, op, prec, after_op} when prec >= min_prec ->
        case parse_unary(after_op, st, depth + 1) do
          {:ok, rhs, st, after_rhs} ->
            {rhs, st, after_rhs} =
              case parse_higher_rhs(after_rhs, rhs, st, prec, depth + 1) do
                {:ok, r, s, rem} -> {r, s, rem}
                :eof_streaming -> throw(:eof_streaming_inner)
              end

            combined = [op, lhs, rhs]
            parse_binary_rhs(after_rhs, combined, st, min_prec, depth + 1)

          :eof_streaming ->
            :eof_streaming
        end

      _ ->
        {:ok, lhs, st, rest}
    end
  catch
    :eof_streaming_inner -> :eof_streaming
  end

  defp parse_higher_rhs(rest, rhs, st, prec, depth) do
    rest_ws = skip_ws_and_comments(rest)

    case peek_binary_op(rest_ws) do
      {:ok, _next_op, next_prec, _} when next_prec > prec ->
        parse_binary_rhs(rest, rhs, st, prec + 1, depth)

      _ ->
        {:ok, rhs, st, rest}
    end
  end

  # Precedence table (lowest to highest):
  # 1: ??
  # 2: ||
  # 3: &&
  # 4: ===, ==, !==, !=
  # 5: <=, >=, <, >
  # 6: +, -
  # 7: *, /, %
  defp peek_binary_op(<<"??", r::binary>>), do: {:ok, "coalesce", 1, r}
  defp peek_binary_op(<<"||", r::binary>>), do: {:ok, "orVal", 2, r}

  defp peek_binary_op(<<"&&", r::binary>>) do
    if starts_with_jsx_element?(skip_ws_and_comments(r)) do
      :none
    else
      {:ok, "andVal", 3, r}
    end
  end

  defp peek_binary_op(<<"===", r::binary>>), do: {:ok, "eq", 4, r}
  defp peek_binary_op(<<"==", r::binary>>), do: {:ok, "eq", 4, r}
  defp peek_binary_op(<<"!==", r::binary>>), do: {:ok, "neq", 4, r}
  defp peek_binary_op(<<"!=", r::binary>>), do: {:ok, "neq", 4, r}
  defp peek_binary_op(<<"<=", r::binary>>), do: {:ok, "lte", 5, r}
  defp peek_binary_op(<<">=", r::binary>>), do: {:ok, "gte", 5, r}
  defp peek_binary_op(<<"<", ch, _::binary>>) when ch == ?/ or ch in ?A..?Z, do: :none
  defp peek_binary_op(<<"<", r::binary>>), do: {:ok, "lt", 5, r}
  defp peek_binary_op(<<">", r::binary>>), do: {:ok, "gt", 5, r}
  defp peek_binary_op(<<"+", r::binary>>), do: {:ok, "plus", 6, r}
  defp peek_binary_op(<<"-", r::binary>>), do: {:ok, "sub", 6, r}
  defp peek_binary_op(<<"*", r::binary>>), do: {:ok, "mul", 7, r}
  defp peek_binary_op(<<"/", ch, _::binary>>) when ch in [?/, ?*, ?>], do: :none
  defp peek_binary_op(<<"/", r::binary>>), do: {:ok, "div", 7, r}
  defp peek_binary_op(<<"%", r::binary>>), do: {:ok, "mod", 7, r}
  defp peek_binary_op(_), do: :none

  defp starts_with_jsx_element?(<<"<", ch, _::binary>>) when ch in ?A..?Z, do: true

  defp starts_with_jsx_element?(<<"(", rest::binary>>) do
    case skip_ws_and_comments(rest) do
      <<"<", ch, _::binary>> when ch in ?A..?Z -> true
      _ -> false
    end
  end

  defp starts_with_jsx_element?(_), do: false

  defp parse_unary(rest, st, depth) do
    if depth > @max_expr_depth do
      fail!("exprs", "Expression exceeds maximum nesting depth of #{@max_expr_depth}")
    end

    rest = skip_ws_and_comments(rest)

    case rest do
      <<"!", after_bang::binary>> ->
        case parse_unary(after_bang, st, depth + 1) do
          {:ok, inner, st, after_inner} -> {:ok, ["not", inner], st, after_inner}
          :eof_streaming -> :eof_streaming
        end

      <<"-", ch, _::binary>> when ch not in ?0..?9 ->
        case parse_unary(binary_part(rest, 1, byte_size(rest) - 1), st, depth + 1) do
          {:ok, inner, st, after_inner} -> {:ok, ["neg", inner], st, after_inner}
          :eof_streaming -> :eof_streaming
        end

      _ ->
        parse_postfix(rest, st, depth)
    end
  end

  # Primary + single-loop O(N) chained member access (`data.a.b.c`, max 16 segments)
  # + method calls (`.length`, `.toLowerCase()`, `.toUpperCase()`, `.trim()`, `.includes(x)`, `.slice(a, b)`, `.filter(...)`, `.map(...)`, `.sortBy(...)`)
  defp parse_postfix(rest, st, depth) do
    case parse_primary(rest, st, depth) do
      {:ok, expr, st, after_prim} ->
        parse_postfix_chain(after_prim, expr, st, 0, depth)

      :eof_streaming ->
        :eof_streaming
    end
  end

  defp parse_postfix_chain(rest, expr, st, seg_count, depth) do
    if depth + seg_count > @max_expr_depth do
      fail!("exprs", "Expression exceeds maximum nesting depth of #{@max_expr_depth}")
    end

    rest_ws = skip_ws_and_comments(rest)

    case rest_ws do
      <<".", after_dot::binary>> ->
        case read_ident(after_dot) do
          {:ok, prop, after_prop} ->
            after_prop_ws = skip_ws_and_comments(after_prop)

            cond do
              # Leave `.map(x => <JSX />)` for `<List>{items.map(...)}</List>` structural child parser
              prop == "map" and jsx_map_callback?(after_prop_ws) ->
                {:ok, expr, st, rest}

              # Method calls
              match?(<<"(", _::binary>>, after_prop_ws) and
                  prop in ~w(toLowerCase toUpperCase trim includes slice filter map sortBy) ->
                case parse_method_call(prop, expr, after_prop_ws, st, depth + seg_count) do
                  {:ok, next_expr, st, after_call} ->
                    parse_postfix_chain(after_call, next_expr, st, seg_count + 1, depth)

                  :eof_streaming ->
                    :eof_streaming
                end

              # `.length` -> ["len", expr]
              prop == "length" ->
                parse_postfix_chain(after_prop, ["len", expr], st, seg_count + 1, depth)

              # Forbidden prototype key
              MapSet.member?(@forbidden_keys, prop) ->
                fail!("exprs", "Forbidden property access `.#{prop}`")

              # Chained `data.a.b.c` in a single ["data", ...] path (P0-4: O(N), max 16)
              is_list(expr) and hd(expr) == "data" ->
                path_len = length(expr) - 1

                if path_len >= @max_path_segments do
                  fail!(
                    "exprs",
                    "Data path exceeds maximum depth of #{@max_path_segments} segments"
                  )
                end

                parse_postfix_chain(after_prop, expr ++ [prop], st, seg_count + 1, depth)

              # General object property access -> ["get", expr, prop]
              true ->
                if seg_count >= @max_path_segments do
                  fail!(
                    "exprs",
                    "Member access chain exceeds maximum depth of #{@max_path_segments}"
                  )
                end

                parse_postfix_chain(after_prop, ["get", expr, prop], st, seg_count + 1, depth)
            end

          :error ->
            if st.streaming?,
              do: :eof_streaming,
              else: fail!("exprs", "Expected property name after `.`")
        end

      <<"[", inner::binary>> ->
        if seg_count >= @max_path_segments do
          fail!("exprs", "Member access chain exceeds maximum depth of #{@max_path_segments}")
        end

        case parse_expr(inner, st, depth + 1) do
          {:ok, idx_expr, st, after_idx} ->
            case expect_char_or_stream(skip_ws_and_comments(after_idx), ?], st.streaming?) do
              {:ok, after_br} ->
                if is_binary(idx_expr) and MapSet.member?(@forbidden_keys, idx_expr) do
                  fail!("exprs", "Forbidden bracket key `#{idx_expr}`")
                end

                next_expr =
                  if is_list(expr) and hd(expr) == "data" and
                       (is_binary(idx_expr) or is_integer(idx_expr)) do
                    if length(expr) - 1 >= @max_path_segments do
                      fail!(
                        "exprs",
                        "Data path exceeds maximum depth of #{@max_path_segments} segments"
                      )
                    end

                    expr ++ [idx_expr]
                  else
                    ["get", expr, idx_expr]
                  end

                parse_postfix_chain(after_br, next_expr, st, seg_count + 1, depth)

              :eof_streaming ->
                :eof_streaming
            end

          :eof_streaming ->
            :eof_streaming
        end

      _ ->
        {:ok, expr, st, rest}
    end
  end

  defp jsx_map_callback?(<<"(", inner::binary>>) do
    case parse_lambda_header(skip_ws_and_comments(inner), true) do
      {:ok, _, _, after_arrow} ->
        starts_with_jsx_element?(skip_ws_and_comments(after_arrow))

      _ ->
        false
    end
  end

  defp jsx_map_callback?(_), do: false

  defp parse_method_call(method, receiver, <<"(", inner::binary>>, st, depth) do
    inner = skip_ws_and_comments(inner)

    case method do
      m when m in ["toLowerCase", "toUpperCase", "trim"] ->
        with {:ok, after_call} <- expect_char_or_stream(inner, ?), st.streaming?) do
          op =
            case m do
              "toLowerCase" -> "lower"
              "toUpperCase" -> "upper"
              "trim" -> "trim"
            end

          {:ok, [op, receiver], st, after_call}
        end

      "includes" ->
        with {:ok, arg, st, r1} <- parse_expr(inner, st, depth + 1),
             {:ok, after_call} <-
               expect_char_or_stream(skip_ws_and_comments(r1), ?), st.streaming?) do
          {:ok, ["includes", receiver, arg], st, after_call}
        end

      "slice" ->
        with {:ok, args, st, after_call} <- parse_call_args(inner, st, depth + 1) do
          case args do
            [start_e] -> {:ok, ["slice", receiver, start_e], st, after_call}
            [start_e, end_e] -> {:ok, ["slice", receiver, start_e, end_e], st, after_call}
            _ -> fail!("exprs", "slice(...) expects 1 or 2 arguments")
          end
        end

      m when m in ["filter", "map", "sortBy"] ->
        if st.lambda_item != nil do
          fail!(
            "exprs",
            "Nested lambda callbacks (`.#{m}` inside lambda) are not supported in L1 JSX"
          )
        end

        with {:ok, item_p, idx_p, after_arrow} <- parse_lambda_header(inner, st.streaming?) do
          scoped = %{st | lambda_item: item_p, lambda_index: idx_p}

          case parse_expr(after_arrow, scoped, depth + 1) do
            {:ok, body_expr, scoped, after_body} ->
              restored = %{scoped | lambda_item: nil, lambda_index: nil}
              after_body = skip_ws_and_comments(after_body)

              case {m, after_body} do
                {"sortBy", <<",", after_comma::binary>>} ->
                  with {:ok, dir_expr, restored, r2} <-
                         parse_expr(after_comma, restored, depth + 1),
                       {:ok, after_call} <-
                         expect_char_or_stream(skip_ws_and_comments(r2), ?), st.streaming?) do
                    dir = if dir_expr in ["asc", "desc"], do: dir_expr, else: "asc"
                    {:ok, ["sortBy", receiver, body_expr, dir], restored, after_call}
                  end

                {_, <<")", after_call::binary>>} ->
                  {:ok, [m, receiver, body_expr], restored, after_call}

                {_, _} when st.streaming? ->
                  :eof_streaming

                _ ->
                  fail!("exprs", "Expected `)` closing `.#{m}(...)`")
              end

            :eof_streaming ->
              :eof_streaming
          end
        end
    end
  end

  defp parse_primary(rest, st, depth) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<>> when st.streaming? ->
        :eof_streaming

      <<"(", inner::binary>> ->
        with {:ok, expr, st, after_inner} <- parse_expr(inner, st, depth + 1),
             {:ok, after_paren} <-
               expect_char_or_stream(skip_ws_and_comments(after_inner), ?), st.streaming?) do
          {:ok, expr, st, after_paren}
        end

      <<q, body::binary>> when q in [?", ?'] ->
        case read_string_body(body, q, st.streaming?) do
          {:ok, s, after_str} -> {:ok, s, st, after_str}
          :eof_streaming -> :eof_streaming
        end

      <<"`", body::binary>> ->
        parse_template_literal(body, [], st, depth + 1)

      <<ch, _::binary>> when ch in ?0..?9 ->
        case read_number(rest, st.streaming?) do
          {:ok, num, after_num} -> {:ok, num, st, after_num}
          :eof_streaming -> :eof_streaming
        end

      <<"-", ch, _::binary>> when ch in ?0..?9 ->
        case read_number(rest, st.streaming?) do
          {:ok, num, after_num} -> {:ok, num, st, after_num}
          :eof_streaming -> :eof_streaming
        end

      _ ->
        case read_ident(rest) do
          {:ok, "true", r} ->
            {:ok, true, st, r}

          {:ok, "false", r} ->
            {:ok, false, st, r}

          {:ok, "null", r} ->
            {:ok, nil, st, r}

          {:ok, "$size", r} ->
            {:ok, ["env", "size"], st, r}

          {:ok, "$now", r} ->
            {:ok, ["env", "now"], st, r}

          {:ok, ident, after_ident} ->
            after_ident_ws = skip_ws_and_comments(after_ident)

            if match?(<<"(", _::binary>>, after_ident_ws) do
              parse_builtin_call(ident, after_ident_ws, st, depth)
            else
              resolve_identifier(ident, st, after_ident)
            end

          :error ->
            fail_or_stream(st.streaming?, "exprs", "Unexpected token in expression")
        end
    end
  end

  defp resolve_identifier(ident, st, after_ident) do
    cond do
      ident == st.lambda_item ->
        {:ok, ["item"], st, after_ident}

      ident == st.lambda_index ->
        {:ok, ["index"], st, after_ident}

      ident == st.event_var ->
        {:ok, ["env", "event"], st, after_ident}

      ident == st.data_var or (is_nil(st.data_var) and ident == "data") ->
        {:ok, ["data"], st, after_ident}

      ident == st.clock_var ->
        {:ok, ["env", "now"], st, after_ident}

      Map.has_key?(st.state_vars, ident) ->
        {:ok, ["state", ident], st, after_ident}

      Map.has_key?(st.derived_vars, ident) ->
        {:ok, ["ref", Map.fetch!(st.derived_vars, ident)], st, after_ident}

      st.streaming? ->
        {:ok, nil, st, after_ident}

      true ->
        fail!("exprs", "Unknown identifier `#{ident}`")
    end
  end

  @builtin_expr_fns ~w(abs floor ceil round concat lower upper trim includes len relTime fmtNum slice get count sum min max filter map sortBy)

  defp parse_builtin_call(name, <<"(", inner::binary>>, st, depth) do
    unless name in @builtin_expr_fns do
      fail!(
        "exprs",
        "Unsupported function call `#{name}(...)` (only whitelisted L1 builtins allowed)"
      )
    end

    case parse_call_args(inner, st, depth + 1) do
      {:ok, args, st, after_call} ->
        # Security check: `get(obj, "constructor")` / `__proto__` / `prototype`
        if name == "get" do
          case args do
            [_obj, key] when is_binary(key) ->
              if MapSet.member?(@forbidden_keys, key) do
                fail!("exprs", "Forbidden key `#{key}` in get(...)")
              end

            _ ->
              :ok
          end
        end

        {:ok, [name | args], st, after_call}

      :eof_streaming ->
        :eof_streaming
    end
  end

  defp parse_call_args(rest, st, depth) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<")", after_call::binary>> ->
        {:ok, [], st, after_call}

      _ ->
        parse_call_args_loop(rest, [], st, depth)
    end
  end

  defp parse_call_args_loop(rest, acc, st, depth) do
    case parse_expr(rest, st, depth) do
      {:ok, arg, st, after_arg} ->
        case skip_ws_and_comments(after_arg) do
          <<",", next::binary>> -> parse_call_args_loop(next, [arg | acc], st, depth)
          <<")", after_call::binary>> -> {:ok, Enum.reverse([arg | acc]), st, after_call}
          <<>> when st.streaming? -> :eof_streaming
          _ -> fail_or_stream(st.streaming?, "exprs", "Expected `,` or `)` in function call")
        end

      :eof_streaming ->
        :eof_streaming
    end
  end

  # Template literal: `Hello ${name}, \$100`
  defp parse_template_literal(rest, parts_rev, st, depth) do
    case read_template_chunk(rest, <<>>, st.streaming?) do
      {:done, lit, after_bt} ->
        parts = Enum.reverse(if lit == "", do: parts_rev, else: [lit | parts_rev])

        case parts do
          [] -> {:ok, "", st, after_bt}
          [single] when is_binary(single) -> {:ok, single, st, after_bt}
          many -> {:ok, ["concat" | many], st, after_bt}
        end

      {:interp, lit, after_open} ->
        parts_rev = if lit == "", do: parts_rev, else: [lit | parts_rev]

        case parse_expr(after_open, st, depth) do
          {:ok, expr, st, after_expr} ->
            case expect_char_or_stream(skip_ws_and_comments(after_expr), ?}, st.streaming?) do
              {:ok, after_brace} ->
                parse_template_literal(after_brace, [expr | parts_rev], st, depth)

              :eof_streaming ->
                :eof_streaming
            end

          :eof_streaming ->
            :eof_streaming
        end

      :eof_streaming ->
        :eof_streaming
    end
  end

  defp read_template_chunk(<<>>, _acc, true), do: :eof_streaming
  defp read_template_chunk(<<>>, _acc, false), do: fail!("exprs", "Unterminated template literal")
  defp read_template_chunk(<<"`", rest::binary>>, acc, _streaming?), do: {:done, acc, rest}
  defp read_template_chunk(<<"${", rest::binary>>, acc, _streaming?), do: {:interp, acc, rest}

  defp read_template_chunk(<<"\\", rest::binary>>, acc, streaming?) do
    case decode_escape(rest, streaming?) do
      {:ok, ch_bin, after_esc} -> read_template_chunk(after_esc, acc <> ch_bin, streaming?)
      :eof_streaming -> :eof_streaming
    end
  end

  defp read_template_chunk(bin, acc, streaming?) do
    len = scan_plain_template_len(bin, 0, byte_size(bin))
    chunk = binary_part(bin, 0, len)
    rest = binary_part(bin, len, byte_size(bin) - len)
    read_template_chunk(rest, acc <> chunk, streaming?)
  end

  defp scan_plain_template_len(_bin, pos, total) when pos >= total, do: pos

  defp scan_plain_template_len(bin, pos, total) do
    case :binary.at(bin, pos) do
      ?` ->
        pos

      ?\\ ->
        pos

      ?$ ->
        if pos + 1 < total and :binary.at(bin, pos + 1) == ?{ do
          pos
        else
          scan_plain_template_len(bin, pos + 1, total)
        end

      _ ->
        scan_plain_template_len(bin, pos + 1, total)
    end
  end

  # ============================================================================
  # Event Handler Parser: () => setX(...), (v) => setQ(v), () => { ... }
  # ============================================================================

  defp parse_handler_fn(rest, st) do
    with {:ok, param_name, _idx, after_arrow} <- parse_lambda_header(rest, st.streaming?) do
      scoped = %{st | event_var: param_name}
      after_arrow = skip_ws_and_comments(after_arrow)

      case after_arrow do
        <<"{", block_inner::binary>> ->
          case parse_handler_block(block_inner, [], scoped) do
            {:ok, ops, scoped, after_block} ->
              restored = %{scoped | event_var: nil}
              {h_idx, restored} = push_handler(restored, ops)
              {:ok, h_idx, restored, after_block}

            :eof_streaming ->
              :eof_streaming
          end

        _ ->
          case parse_handler_stmt(after_arrow, scoped) do
            {:ok, op, scoped, after_stmt} ->
              restored = %{scoped | event_var: nil}
              {h_idx, restored} = push_handler(restored, [op])
              {:ok, h_idx, restored, after_stmt}

            :eof_streaming ->
              :eof_streaming
          end
      end
    end
  end

  defp parse_handler_block(rest, ops_rev, st) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<"}", after_block::binary>> ->
        ops = Enum.reverse(ops_rev)

        if ops == [] and not st.streaming? do
          fail!("handlers", "Handler block must contain at least one statement")
        end

        {:ok, ops, st, after_block}

      <<>> when st.streaming? ->
        :eof_streaming

      _ ->
        if length(ops_rev) >= @max_handler_ops do
          fail!("handlers", "Handler exceeds maximum of #{@max_handler_ops} operations")
        end

        case parse_handler_stmt(rest, st) do
          {:ok, op, st, after_stmt} ->
            after_stmt = skip_optional_semi(after_stmt)
            parse_handler_block(after_stmt, [op | ops_rev], st)

          :eof_streaming ->
            :eof_streaming
        end
    end
  end

  defp parse_handler_stmt(rest, st) do
    rest = skip_ws_and_comments(rest)

    with {:ok, fn_name, after_name} <- read_ident_or_stream(rest, st.streaming?),
         {:ok, inner} <-
           expect_char_or_stream(skip_ws_and_comments(after_name), ?(, st.streaming?) do
      cond do
        Map.has_key?(st.setter_vars, fn_name) ->
          slot_key = Map.fetch!(st.setter_vars, fn_name)
          slot_type = Map.fetch!(st.state_vars, slot_key)

          with {:ok, arg_expr, st, after_arg} <- parse_expr(inner, st, 0),
               {:ok, after_call} <-
                 expect_char_or_stream(skip_ws_and_comments(after_arg), ?), st.streaming?) do
            {op, st} = optimize_setter_op(slot_key, slot_type, arg_expr, st)
            {:ok, op, st, after_call}
          end

        fn_name in ["copy", "request", "openUrl"] ->
          with {:ok, arg_expr, st, after_arg} <- parse_expr(inner, st, 0),
               {:ok, after_call} <-
                 expect_char_or_stream(skip_ws_and_comments(after_arg), ?), st.streaming?) do
            if fn_name == "openUrl" and is_binary(arg_expr) and not safe_https_url?(arg_expr) and
                 not st.streaming? do
              fail!("handlers", "openUrl(...) requires a safe https:// URL")
            end

            {ref, st} = expr_to_ref_or_inline(st, arg_expr)
            {:ok, [fn_name, ref], st, after_call}
          end

        fn_name in ["expand", "refresh"] ->
          with {:ok, after_call} <-
                 expect_char_or_stream(skip_ws_and_comments(inner), ?), st.streaming?) do
            {:ok, [fn_name], st, after_call}
          end

        true ->
          fail_or_stream(
            st.streaming?,
            "handlers",
            "Unsupported handler action `#{fn_name}(...)`"
          )
      end
    end
  end

  # Only optimize `setX(!x)` -> `["toggle", "x"]`, and `setX(x + d)` / `setX(x - d)` -> `["inc", ...]`
  # STRICTLY when slot_type == "number" AND delta is numeric (never string concat!).
  defp optimize_setter_op(key, _slot_type, ["not", ["state", key]], st) do
    {["toggle", key], st}
  end

  defp optimize_setter_op(key, "number", [op, ["state", key], delta], st)
       when op in ["add", "plus"] and is_number(delta) do
    {ref, st} = expr_to_ref_or_inline(st, delta)
    {["inc", key, ref], st}
  end

  defp optimize_setter_op(key, "number", [op, delta, ["state", key]], st)
       when op in ["add", "plus"] and is_number(delta) do
    {ref, st} = expr_to_ref_or_inline(st, delta)
    {["inc", key, ref], st}
  end

  defp optimize_setter_op(key, "number", ["sub", ["state", key], delta], st)
       when is_number(delta) do
    {ref, st} = expr_to_ref_or_inline(st, -delta)
    {["inc", key, ref], st}
  end

  defp optimize_setter_op(key, _slot_type, expr, st) do
    {ref, st} = expr_to_ref_or_inline(st, expr)
    {["set", key, ref], st}
  end

  # In PR 1 `cirVm.ts`, top-level `evalCirExpr(payload, arg, env)` treats any integer `arg`
  # as `payload.exprs[arg]`. Therefore numeric literals in handler ops (`set`, `inc`, etc.)
  # MUST be interned into `exprs` and referenced by exprId, never emitted raw!
  defp expr_to_ref_or_inline(st, expr) when is_number(expr) do
    push_expr(st, expr)
  end

  defp expr_to_ref_or_inline(st, expr) do
    if static_primitive?(expr) do
      {expr, st}
    else
      push_expr(st, expr)
    end
  end

  # ============================================================================
  # Lambda Header Helper
  # ============================================================================

  defp looks_like_arrow_fn?(<<"(", _::binary>> = bin) do
    case parse_lambda_header(bin, true) do
      {:ok, _, _, _} -> true
      _ -> false
    end
  end

  defp looks_like_arrow_fn?(bin) do
    case read_ident(bin) do
      {:ok, _id, after_id} -> match?(<<"=>", _::binary>>, skip_ws(after_id))
      _ -> false
    end
  end

  defp parse_lambda_header(<<"(", rest::binary>>, streaming?) do
    rest = skip_ws_and_comments(rest)

    case rest do
      <<")", after_p::binary>> ->
        case skip_ws_and_comments(after_p) do
          <<"=>", after_arrow::binary>> -> {:ok, nil, nil, after_arrow}
          _ when streaming? -> :eof_streaming
          _ -> fail!("code", "Expected `=>` after `()`")
        end

      _ ->
        with {:ok, p1, r1} <- read_ident_or_stream(rest, streaming?) do
          r1 = skip_ws_and_comments(r1)

          case r1 do
            <<",", r2::binary>> ->
              with {:ok, p2, r3} <- read_ident_or_stream(skip_ws_and_comments(r2), streaming?),
                   {:ok, r4} <- expect_char_or_stream(skip_ws_and_comments(r3), ?), streaming?),
                   {:ok, after_arrow} <-
                     expect_arrow_or_stream(skip_ws_and_comments(r4), streaming?) do
                {:ok, p1, p2, after_arrow}
              end

            <<")", r2::binary>> ->
              with {:ok, after_arrow} <-
                     expect_arrow_or_stream(skip_ws_and_comments(r2), streaming?) do
                {:ok, p1, nil, after_arrow}
              end

            _ when streaming? ->
              :eof_streaming

            _ ->
              fail!("code", "Malformed arrow function parameters")
          end
        end
    end
  end

  defp parse_lambda_header(rest, streaming?) do
    with {:ok, p1, r1} <- read_ident_or_stream(rest, streaming?),
         {:ok, after_arrow} <- expect_arrow_or_stream(skip_ws_and_comments(r1), streaming?) do
      {:ok, p1, nil, after_arrow}
    end
  end

  defp expect_arrow_or_stream(<<"=>", rest::binary>>, _streaming?), do: {:ok, rest}
  defp expect_arrow_or_stream(<<>>, true), do: :eof_streaming
  defp expect_arrow_or_stream(_, true), do: :eof_streaming
  defp expect_arrow_or_stream(_, false), do: fail!("code", "Expected `=>` in arrow function")

  # ============================================================================
  # Table Builders (with pre-allocation budget checks)
  # ============================================================================

  defp push_expr(st, expr) do
    if st.expr_count >= @max_exprs do
      fail!("exprs", "Exceeds maximum of #{@max_exprs} expressions")
    end

    depth = compute_expr_vm_depth(expr, st.expr_depths)

    if depth > @max_expr_depth do
      fail!("exprs", "Expression exceeds maximum VM depth of #{@max_expr_depth}")
    end

    idx = st.expr_count

    {idx,
     %{
       st
       | exprs_rev: [expr | st.exprs_rev],
         expr_depths: Map.put(st.expr_depths, idx, depth),
         expr_count: idx + 1
     }}
  end

  defp compute_expr_vm_depth(["ref", target], depths) when is_integer(target) do
    1 + Map.get(depths, target, 0)
  end

  defp compute_expr_vm_depth([_op | args], depths) do
    max_arg =
      Enum.reduce(args, 0, fn arg, acc ->
        max(acc, compute_expr_vm_depth(arg, depths))
      end)

    1 + max_arg
  end

  defp compute_expr_vm_depth(_, _depths), do: 1

  defp push_handler(st, ops) do
    if st.handler_count >= @max_handlers do
      fail!("handlers", "Exceeds maximum of #{@max_handlers} handlers")
    end

    idx = st.handler_count
    {idx, %{st | handlers_rev: [ops | st.handlers_rev], handler_count: idx + 1}}
  end

  defp push_node(st, node) do
    if st.node_count >= @max_nodes do
      fail!("nodes", "Exceeds maximum of #{@max_nodes} nodes")
    end

    idx = st.node_count
    {idx, %{st | nodes_rev: [node | st.nodes_rev], node_count: idx + 1}}
  end

  # ============================================================================
  # Finalization, Meaningful Summary Extraction, & O(N) Regular Budget Check
  # ============================================================================

  defp finalize_cir(st, root_idx, opts, has_ui_wrapper?) do
    consts = Enum.reverse(st.consts_rev)
    exprs = Enum.reverse(st.exprs_rev)
    handlers = Enum.reverse(st.handlers_rev)
    raw_nodes = Enum.reverse(st.nodes_rev)

    # Step 1: Normalize and silently strip unknown icons, and silently strip
    # nil/empty/unsafe `src` on any `{name, src}` person objects across nodes,
    # data, state, consts, and exprs (never crash a card on bad avatar src).
    meta_icon = normalize_optional_icon(first_non_empty([st.meta["icon"]]))

    with {:ok, clean_data} <- sanitize_person_srcs(st.data),
         {:ok, clean_state} <- sanitize_person_srcs(st.state_slots),
         {:ok, clean_consts} <- sanitize_person_srcs(consts),
         {:ok, clean_nodes} <- sanitize_nodes_people_srcs(raw_nodes) do
      normalized_nodes = normalize_icons_in_nodes(clean_nodes)

      # Step 2: True O(n) single-pass anti-slop canonicalization.
      nodes = canonicalize_nodes(normalized_nodes, root_idx, meta_icon, exprs, clean_data)

      title =
        first_non_empty([
          Keyword.get(opts, :title),
          st.meta["title"],
          extract_root_title(nodes, root_idx)
        ])
        |> then(fn
          nil -> nil
          t -> String.slice(t, 0, @max_title_chars)
        end)

      icon = first_non_empty([meta_icon, extract_root_icon(nodes, root_idx)])
      source = first_non_empty([st.meta["source"]])
      observed_at = first_non_empty([st.meta["observedAt"]])

      explicit_summary = first_non_empty([Keyword.get(opts, :summary), st.meta["summary"]])

      summary =
        case explicit_summary do
          s when is_binary(s) ->
            String.slice(s, 0, @max_summary_chars)

          nil ->
            synthesize_data_carrying_summary(title, nodes, clean_data, exprs)
        end

      streaming_flag =
        if st.streaming? do
          not (has_ui_wrapper? and st.closed_ui_wrapper?)
        else
          false
        end

      cir =
        %{
          "version" => @cir_version,
          "format" => @cir_format,
          "summary" => summary,
          "streaming" => streaming_flag,
          "clock" => st.clock,
          "consts" => clean_consts,
          "data" => clean_data,
          "state" => clean_state,
          "exprs" => exprs,
          "handlers" => handlers,
          "nodes" => nodes,
          "root" => root_idx
        }
        |> maybe_put("title", title)
        |> maybe_put("icon", icon)
        |> maybe_put("source", source)
        |> maybe_put("observedAt", observed_at)

      if streaming_flag do
        with :ok <- check_data_bytes(clean_data),
             :ok <- validate_data_people_srcs(clean_data),
             :ok <- validate_streaming_node_media(nodes),
             :ok <- check_state_bytes(clean_state),
             :ok <- check_total_payload_bytes(cir) do
          {:ok, cir}
        end
      else
        with :ok <- validate_cir(cir, home_widget: st.home_widget?) do
          {:ok, cir}
        end
      end
    else
      {:error, :depth_exceeded} ->
        {:error, "data", "CIR data/state exceeds maximum nesting depth of 16",
         "Flatten nested objects in data or state"}
    end
  end

  @doc """
  Strictly sanitizes static `people` avatar lists on `<Surface>` and `<Item>` nodes.
  Any `src` that does not pass `safe_media_src?/1` (including relative filenames like
  `"avatar.png"`, plain tokens like `"organic"`, `nil`, or empty strings) is stripped
  while preserving `name`.
  """
  @spec sanitize_nodes_people_srcs(list()) :: {:ok, list()}
  def sanitize_nodes_people_srcs(nodes) when is_list(nodes) do
    clean_nodes =
      Enum.map(nodes, fn
        %{"type" => type, "props" => %{"people" => people} = props} = node
        when type in ["Surface", "Item"] and is_list(people) ->
          clean_people = Enum.map(people, &sanitize_static_person_entry/1)
          Map.put(node, "props", Map.put(props, "people", clean_people))

        node ->
          node
      end)

    {:ok, clean_nodes}
  end

  defp sanitize_static_person_entry(%{"src" => src} = entry) do
    if is_binary(src) and safe_media_src?(src) do
      entry
    else
      Map.delete(entry, "src")
    end
  end

  defp sanitize_static_person_entry(entry), do: entry

  defp normalize_optional_icon(nil), do: nil

  defp normalize_optional_icon(icon) when is_binary(icon) do
    trimmed = String.trim(icon)

    cond do
      trimmed == "" ->
        nil

      String.starts_with?(trimmed, ["https://", "/", "cas:"]) ->
        if safe_media_src?(trimmed), do: trimmed, else: nil

      true ->
        norm = trimmed |> String.downcase() |> String.replace(~r/[\s_]+/, "-")
        resolved = Map.get(@icon_aliases, norm, norm)
        if MapSet.member?(@allowed_icons, resolved), do: resolved, else: nil
    end
  end

  defp normalize_optional_icon(_), do: nil

  defp normalize_icons_in_nodes(nodes) when is_list(nodes) do
    Enum.map(nodes, fn
      %{"type" => type, "props" => %{"icon" => icon} = props} = node
      when type in ["Surface", "Item"] and is_binary(icon) ->
        case normalize_optional_icon(icon) do
          nil -> Map.put(node, "props", Map.delete(props, "icon"))
          valid -> Map.put(node, "props", Map.put(props, "icon", valid))
        end

      node ->
        node
    end)
  end

  defp validate_streaming_node_media(nodes) when is_list(nodes) do
    Enum.reduce_while(nodes, :ok, fn
      %{"type" => type, "props" => %{} = props}, :ok
      when type in ["Surface", "Item", "Media", "LinkCard"] ->
        case check_special_component_props(type, props) do
          :ok -> {:cont, :ok}
          err -> {:halt, err}
        end

      _node, :ok ->
        {:cont, :ok}
    end)
  end

  defp extract_root_title(nodes, root_idx) do
    case Enum.at(nodes, root_idx) do
      %{"props" => %{"title" => t}} when is_binary(t) -> t
      _ -> nil
    end
  end

  defp extract_root_icon(nodes, root_idx) do
    case Enum.at(nodes, root_idx) do
      %{"props" => %{"icon" => icon}} when is_binary(icon) -> icon
      _ -> nil
    end
  end

  # True O(n) single-pass anti-slop canonicalization (zero put_elem tuple copies):
  # 1. Single DFS collects all Lists grouped by their nearest enclosing Surface.
  # 2. For a Surface, ONLY when ALL Lists under it share the exact same static
  #    valid icon (static Lists >= 2 items; `each` Lists not backed by a static
  #    data array of < 2 items), AND either the Surface has no header icon (so
  #    the icon is hoisted) OR already carries that exact same icon, schedule
  #    the Surface hoist and Item icon removals in a patch map.
  # 3. Single sequential rebuild of the `nodes` list applying patches in O(n).
  defp canonicalize_nodes(nodes, root_idx, meta_icon, exprs, data)
       when is_list(nodes) and is_integer(root_idx) and root_idx >= 0 and
              root_idx < length(nodes) do
    nodes_tuple = List.to_tuple(nodes)
    exprs_tuple = List.to_tuple(exprs)

    {surface_lists, _visited} =
      collect_surface_lists(
        root_idx,
        nil,
        nodes_tuple,
        exprs_tuple,
        data,
        %{},
        MapSet.new()
      )

    patches =
      Enum.reduce(surface_lists, %{}, fn {surface_idx, entries}, acc ->
        compute_surface_icon_patches(surface_idx, entries, nodes_tuple, root_idx, meta_icon, acc)
      end)

    if map_size(patches) == 0 do
      nodes
    else
      nodes
      |> Enum.with_index()
      |> Enum.map(fn {node, idx} ->
        case Map.get(patches, idx) do
          nil ->
            node

          {:set_icon, icon} ->
            Map.put(node, "props", Map.put(node["props"] || %{}, "icon", icon))

          :strip_icon ->
            Map.put(node, "props", Map.delete(node["props"] || %{}, "icon"))
        end
      end)
    end
  end

  defp canonicalize_nodes(nodes, _root_idx, _meta_icon, _exprs, _data), do: nodes

  defp collect_surface_lists(idx, surface_idx, nodes_tuple, exprs_tuple, data, acc, visited) do
    cond do
      not is_integer(idx) or idx < 0 or idx >= tuple_size(nodes_tuple) ->
        {acc, visited}

      MapSet.member?(visited, idx) ->
        {acc, visited}

      true ->
        visited = MapSet.put(visited, idx)
        node = elem(nodes_tuple, idx)
        next_surface_idx = if node["type"] == "Surface", do: idx, else: surface_idx

        acc =
          if node["type"] == "List" and is_integer(next_surface_idx) do
            entry = classify_list_icons(node, nodes_tuple, exprs_tuple, data)
            Map.update(acc, next_surface_idx, [entry], &[entry | &1])
          else
            acc
          end

        child_indices =
          List.wrap(node["children"]) ++
            case node["each"] do
              %{"templateNode" => tpl} when is_integer(tpl) -> [tpl]
              _ -> []
            end ++
            case node["cases"] do
              %{} = cases -> cases |> Map.values() |> Enum.flat_map(&List.wrap/1)
              _ -> []
            end

        Enum.reduce(child_indices, {acc, visited}, fn c_idx, {a, vis} ->
          collect_surface_lists(c_idx, next_surface_idx, nodes_tuple, exprs_tuple, data, a, vis)
        end)
    end
  end

  defp classify_list_icons(list_node, nodes_tuple, exprs_tuple, data) do
    case list_node["each"] do
      %{"templateNode" => tpl_idx, "listExpr" => list_expr}
      when is_integer(tpl_idx) and tpl_idx >= 0 and tpl_idx < tuple_size(nodes_tuple) ->
        if static_each_list_too_short?(list_expr, exprs_tuple, data) do
          :mixed
        else
          case elem(nodes_tuple, tpl_idx) do
            %{"type" => "Item", "props" => %{"icon" => icon}} when is_binary(icon) ->
              {:uniform, icon, [tpl_idx]}

            _ ->
              :mixed
          end
        end

      _ ->
        case list_node["children"] do
          children when is_list(children) and length(children) >= 2 ->
            case uniform_item_icon(children, nodes_tuple) do
              {:ok, icon} -> {:uniform, icon, children}
              :none -> :mixed
            end

          _ ->
            :mixed
        end
    end
  end

  defp static_each_list_too_short?(list_expr, exprs_tuple, data) when is_map(data) do
    expr =
      if is_integer(list_expr) and list_expr >= 0 and list_expr < tuple_size(exprs_tuple),
        do: elem(exprs_tuple, list_expr),
        else: list_expr

    case expr do
      ["data" | path] when path != [] ->
        case resolve_data_path(data, path) do
          [_, _ | _] -> false
          _ -> true
        end

      _ ->
        # Unknown runtime length (e.g. filter/map/state): conservatively preserve row icons.
        true
    end
  end

  defp static_each_list_too_short?(_list_expr, _exprs_tuple, _data), do: true

  defp resolve_data_path(val, []), do: val

  defp resolve_data_path(map, [key | rest]) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, next} -> resolve_data_path(next, rest)
      :error -> :missing
    end
  end

  defp resolve_data_path(_, _), do: :missing

  defp compute_surface_icon_patches(surface_idx, entries, nodes_tuple, root_idx, meta_icon, acc) do
    case merge_surface_list_entries(entries) do
      {:uniform, icon, item_indices} ->
        surface = elem(nodes_tuple, surface_idx)
        props = surface["props"] || %{}
        has_surface_icon_prop? = Map.has_key?(props, "icon") and not is_nil(props["icon"])

        cond do
          has_surface_icon_prop? ->
            if is_binary(props["icon"]) and props["icon"] == icon do
              Enum.reduce(item_indices, acc, &Map.put(&2, &1, :strip_icon))
            else
              # Surface carries a dynamic `$expr` icon or a different static icon: preserve row icons.
              acc
            end

          surface_idx == root_idx and is_binary(meta_icon) and meta_icon != "" ->
            if meta_icon == icon do
              Enum.reduce(item_indices, acc, &Map.put(&2, &1, :strip_icon))
            else
              acc
            end

          true ->
            acc
            |> Map.put(surface_idx, {:set_icon, icon})
            |> then(fn m -> Enum.reduce(item_indices, m, &Map.put(&2, &1, :strip_icon)) end)
        end

      :mixed ->
        acc
    end
  end

  defp merge_surface_list_entries(entries) do
    Enum.reduce_while(entries, :init, fn
      {:uniform, icon, indices}, :init ->
        {:cont, {:uniform, icon, indices}}

      {:uniform, icon, indices}, {:uniform, icon, acc_indices} ->
        {:cont, {:uniform, icon, indices ++ acc_indices}}

      _, _ ->
        {:halt, :mixed}
    end)
    |> case do
      {:uniform, _, _} = ok -> ok
      _ -> :mixed
    end
  end

  defp uniform_item_icon(children, nodes_tuple) do
    total = tuple_size(nodes_tuple)

    Enum.reduce_while(children, :init, fn child_idx, acc ->
      if is_integer(child_idx) and child_idx >= 0 and child_idx < total do
        case elem(nodes_tuple, child_idx) do
          %{"type" => "Item", "props" => %{"icon" => icon}} when is_binary(icon) ->
            trimmed = String.trim(icon)

            cond do
              trimmed == "" -> {:halt, :none}
              acc == :init -> {:cont, {:ok, trimmed}}
              acc == {:ok, trimmed} -> {:cont, acc}
              true -> {:halt, :none}
            end

          _ ->
            {:halt, :none}
        end
      else
        {:halt, :none}
      end
    end)
    |> case do
      {:ok, _} = ok -> ok
      _ -> :none
    end
  end

  # P0-2 / P1: Standalone human-readable summary with O(N) topological memoization
  # and strict per-value character capping to prevent exponential concat blowup.
  defp synthesize_data_carrying_summary(title, nodes, data, exprs) do
    expr_memo = eval_summary_exprs_topological(exprs, data)
    snippets = collect_summary_snippets(nodes, data, expr_memo, [])

    body =
      snippets
      |> Enum.uniq()
      |> Enum.take(8)
      |> Enum.join("; ")

    cond do
      is_binary(title) and body != "" ->
        String.slice("#{title}: #{body}", 0, @max_summary_chars)

      body != "" ->
        String.slice(body, 0, @max_summary_chars)

      map_size(data) > 0 ->
        data_pairs =
          data
          |> Enum.sort_by(fn {k, _} -> k end)
          |> Enum.take(6)
          |> Enum.map(fn {k, v} -> "#{k}=#{summarize_val(v)}" end)
          |> Enum.join(", ")

        prefix = if is_binary(title), do: "#{title}: ", else: ""
        String.slice(prefix <> data_pairs, 0, @max_summary_chars)

      is_binary(title) ->
        title

      true ->
        "Structured view"
    end
  end

  defp eval_summary_exprs_topological(exprs, data) do
    {memo, _} =
      Enum.reduce(exprs, {%{}, 0}, fn expr, {acc, idx} ->
        val = eval_summary_expr(expr, data, acc, 0)
        {Map.put(acc, idx, cap_summary_val(val)), idx + 1}
      end)

    memo
  end

  defp cap_summary_val(s) when is_binary(s) do
    if byte_size(s) > @max_summary_chars, do: String.slice(s, 0, @max_summary_chars), else: s
  end

  defp cap_summary_val(v), do: v

  defp collect_summary_snippets([], _data, _memo, acc), do: Enum.reverse(acc)

  defp collect_summary_snippets([node | rest], data, memo, acc) do
    props = node["props"] || %{}

    added =
      case node["type"] do
        "Metric" ->
          lbl = resolve_summary_val(props["label"], memo)
          val = resolve_summary_val(props["value"], memo)
          unit = resolve_summary_val(props["unit"], memo)

          cond do
            val != "" and lbl != "" -> ["#{lbl}: #{val}#{unit}"]
            val != "" -> ["#{val}#{unit}"]
            true -> []
          end

        "Text" ->
          txt = resolve_summary_val(props["text"], memo)
          if txt != "", do: [txt], else: []

        "Kv" ->
          (props["items"] || [])
          |> Enum.take(4)
          |> Enum.flat_map(fn
            %{"label" => l, "value" => v} ->
              ls = resolve_summary_val(l, memo)
              vs = resolve_summary_val(v, memo)
              if ls != "" and vs != "", do: ["#{ls}: #{vs}"], else: []

            _ ->
              []
          end)

        "Badge" ->
          lbl = resolve_summary_val(props["label"], memo)
          if lbl != "", do: [lbl], else: []

        "Item" ->
          t = resolve_summary_val(props["title"], memo)
          if t != "", do: [t], else: []

        _ ->
          []
      end

    collect_summary_snippets(rest, data, memo, Enum.reverse(added) ++ acc)
  end

  defp resolve_summary_val(nil, _memo), do: ""
  defp resolve_summary_val(v, _memo) when is_binary(v), do: String.trim(v)
  defp resolve_summary_val(v, _memo) when is_number(v), do: to_string(v)
  defp resolve_summary_val(v, _memo) when is_boolean(v), do: to_string(v)

  defp resolve_summary_val(%{"$expr" => idx}, memo) when is_integer(idx) do
    case Map.get(memo, idx) do
      nil -> ""
      v when is_binary(v) -> String.trim(v)
      v when is_number(v) or is_boolean(v) -> to_string(v)
      _ -> ""
    end
  end

  defp resolve_summary_val(_, _memo), do: ""

  defp eval_summary_expr(_e, _data, _memo, depth) when depth > @max_expr_depth, do: nil

  defp eval_summary_expr(v, _data, _memo, _d) when is_binary(v) or is_number(v) or is_boolean(v),
    do: v

  defp eval_summary_expr(["data" | path], data, _memo, _d), do: dig_data(data, path)

  defp eval_summary_expr(["ref", idx], _data, memo, _d) when is_integer(idx),
    do: Map.get(memo, idx)

  defp eval_summary_expr(["concat" | args], data, memo, d) do
    {chunks_rev, _len} =
      Enum.reduce_while(args, {[], 0}, fn a, {acc, len} ->
        piece = summary_to_str(eval_summary_expr(a, data, memo, d + 1))

        next_len = len + byte_size(piece)

        if next_len >= @max_summary_chars do
          remaining = max(@max_summary_chars - len, 0)
          {:halt, {[String.slice(piece, 0, remaining) | acc], @max_summary_chars}}
        else
          {:cont, {[piece | acc], next_len}}
        end
      end)

    chunks_rev |> Enum.reverse() |> IO.iodata_to_binary()
  end

  defp eval_summary_expr(["plus", a, b], data, memo, d) do
    va = eval_summary_expr(a, data, memo, d + 1)
    vb = eval_summary_expr(b, data, memo, d + 1)

    cond do
      is_binary(va) or is_binary(vb) ->
        cap_summary_val(summary_to_str(va) <> summary_to_str(vb))

      is_number(va) and is_number(vb) ->
        try do
          va + vb
        rescue
          ArithmeticError -> nil
        end

      true ->
        nil
    end
  end

  defp eval_summary_expr(["orVal", a, b], data, memo, d) do
    va = eval_summary_expr(a, data, memo, d + 1)
    if cir_truthy?(va), do: va, else: eval_summary_expr(b, data, memo, d + 1)
  end

  defp eval_summary_expr(["andVal", a, b], data, memo, d) do
    va = eval_summary_expr(a, data, memo, d + 1)
    if cir_truthy?(va), do: eval_summary_expr(b, data, memo, d + 1), else: va
  end

  defp eval_summary_expr(["fmtNum", a | _], data, memo, d),
    do: eval_summary_expr(a, data, memo, d + 1)

  defp eval_summary_expr(_, _data, _memo, _d), do: nil

  # Total string coercion matching PR 1 `cirToStr`: nil, maps, and lists become "".
  defp summary_to_str(nil), do: ""
  defp summary_to_str(v) when is_binary(v), do: v
  defp summary_to_str(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp summary_to_str(_), do: ""

  defp dig_data(cur, []), do: cur

  defp dig_data(cur, [k | rest]) when is_map(cur) and is_binary(k),
    do: dig_data(Map.get(cur, k), rest)

  defp dig_data(cur, [i | rest]) when is_list(cur) and is_integer(i) and i >= 0,
    do: dig_data(Enum.at(cur, i), rest)

  defp dig_data(_, _), do: nil

  defp summarize_val(v) when is_binary(v), do: String.slice(v, 0, 40)
  defp summarize_val(v) when is_number(v) or is_boolean(v), do: to_string(v)
  defp summarize_val(v) when is_list(v), do: "#{length(v)} items"
  defp summarize_val(v) when is_map(v), do: "#{map_size(v)} fields"
  defp summarize_val(nil), do: "null"

  defp check_data_bytes(data) do
    case Jason.encode(data) do
      {:ok, encoded} when byte_size(encoded) <= @max_data_bytes ->
        :ok

      {:ok, _} ->
        {:error, "data", "Data exceeds 64 KiB budget", "Reduce data payload size"}

      {:error, _} ->
        {:error, "data", "Data is not JSON-encodable", "Use valid JSON values in data"}
    end
  end

  defp check_state_bytes(state_slots) do
    case Jason.encode(state_slots) do
      {:ok, encoded} when byte_size(encoded) <= @max_state_bytes ->
        :ok

      {:ok, _} ->
        {:error, "state", "State exceeds 32 KiB budget", "Reduce initial state size"}

      {:error, _} ->
        {:error, "state", "State is not JSON-encodable", "Use valid JSON values in useState"}
    end
  end

  defp check_total_payload_bytes(cir) do
    case Jason.encode(cir) do
      {:ok, encoded} when byte_size(encoded) <= @max_payload_bytes ->
        :ok

      {:ok, _} ->
        {:error, "payload", "Compiled CIR v1 payload exceeds 256 KiB",
         "Reduce UI nodes, state, or data"}

      {:error, _} ->
        {:error, "payload", "Compiled CIR v1 payload is not JSON-encodable",
         "Check data/state values"}
    end
  end

  # P0-4: O(N) topological evaluation of `$size == "small"` (hard) and
  # `"medium"` / `"large"` (soft advisory) visibility budgets.
  defp maybe_check_small_budget(_cir, false), do: :ok

  defp maybe_check_small_budget(cir, true) do
    counts = count_tile_nodes(cir, "small")

    match_hint =
      "Use <Match small={...} medium={...} large={...} default={...}> to tailor each Home tile size."

    cond do
      counts.metrics > @max_small_metrics ->
        {:error, "layout",
         "Small tile budget exceeded: #{counts.metrics} Metric nodes (max #{@max_small_metrics})",
         match_hint}

      counts.list_items > @max_small_list_items ->
        {:error, "layout",
         "Small tile budget exceeded: #{counts.list_items} static list items (max #{@max_small_list_items})",
         match_hint}

      counts.actions > @max_small_actions ->
        {:error, "layout",
         "Small tile budget exceeded: #{counts.actions} interactive buttons (max #{@max_small_actions})",
         match_hint}

      true ->
        :ok
    end
  end

  @doc """
  Evaluates O(N) topological tile budgets for `medium` and `large` Home widget sizes
  and returns soft advisory messages without rejecting compilation.

  Options:
  - `:home_widget` — when `false`, returns `[]` (unpinned Chat cards are unrestricted).
  """
  @spec tile_budget_advisories(term(), keyword()) :: [String.t()]
  def tile_budget_advisories(cir, opts \\ [])

  def tile_budget_advisories(cir, opts) when is_map(cir) and is_list(opts) do
    if Keyword.get(opts, :home_widget, true) == true do
      medium_counts = count_tile_nodes(cir, "medium")
      large_counts = count_tile_nodes(cir, "large")

      build_size_advisories("Medium", medium_counts, %{
        metrics: @max_medium_metrics,
        list_items: @max_medium_list_items,
        actions: @max_medium_actions
      }) ++
        build_size_advisories("Large", large_counts, %{
          metrics: @max_large_metrics,
          list_items: @max_large_list_items,
          actions: @max_large_actions
        })
    else
      []
    end
  end

  def tile_budget_advisories(_cir, _opts), do: []

  defp build_size_advisories(label, counts, limits) do
    match_hint =
      "Use <Match small={...} medium={...} large={...} default={...}> to tailor each tile size (pass `widget_id` when updating an existing widget)."

    []
    |> maybe_append_advisory(
      counts.metrics > limits.metrics,
      "#{label} tile advisory: #{counts.metrics} Metric nodes (recommended max #{limits.metrics}). #{match_hint}"
    )
    |> maybe_append_advisory(
      counts.list_items > limits.list_items,
      "#{label} tile advisory: #{counts.list_items} static list items (recommended max #{limits.list_items}). #{match_hint}"
    )
    |> maybe_append_advisory(
      counts.actions > limits.actions,
      "#{label} tile advisory: #{counts.actions} interactive buttons (recommended max #{limits.actions}). #{match_hint}"
    )
  end

  defp maybe_append_advisory(acc, false, _msg), do: acc
  defp maybe_append_advisory(acc, true, msg), do: acc ++ [msg]

  defp count_tile_nodes(cir, size_val) do
    consts = cir["consts"] || []
    exprs = cir["exprs"] || []
    nodes = cir["nodes"] || []
    handlers = cir["handlers"] || []
    root = cir["root"]

    if is_list(consts) and is_list(exprs) and is_list(nodes) and is_list(handlers) and
         is_integer(root) and nodes != [] do
      consts_tuple = List.to_tuple(consts)
      exprs_tuple = List.to_tuple(exprs)
      nodes_tuple = List.to_tuple(nodes)
      handlers_tuple = List.to_tuple(handlers)

      has_explicit_medium? =
        cir_has_explicit_medium?(root, nodes_tuple, exprs_tuple, consts_tuple, handlers_tuple)

      eval_ctx = %{
        consts: consts_tuple,
        exprs: exprs_tuple,
        size: size_val,
        explicit_medium?: has_explicit_medium?
      }

      # Precompute every expr[0..n-1] in ONE linear topological pass!
      eval_table = eval_exprs_topological(exprs, eval_ctx)

      {counts, _memo} =
        count_nodes_for_size(
          root,
          nodes_tuple,
          eval_table,
          eval_ctx,
          MapSet.new(),
          %{}
        )

      counts
    else
      @zero_tile_counts
    end
  end

  # Reachable scan parity with cirVm.ts `cirHasExplicitMedium`: ignores unreferenced orphan
  # nodes/exprs and only treats reachable Match.cases["medium"] or reachable eq/neq comparing
  # $size against "medium" as explicit medium authoring.
  defp cir_has_explicit_medium?(root, nodes_tuple, exprs_tuple, consts_tuple, handlers_tuple) do
    ctx = %{
      nodes: nodes_tuple,
      exprs: exprs_tuple,
      consts: consts_tuple,
      handlers: handlers_tuple
    }

    init_seen = %{nodes: MapSet.new(), exprs: MapSet.new(), handlers: MapSet.new()}
    {found?, _seen} = medium_walk_node(root, 0, ctx, init_seen)
    found?
  end

  defp medium_walk_node(idx, depth, ctx, seen)
       when is_integer(idx) and depth <= @max_depth and idx >= 0 and idx < tuple_size(ctx.nodes) do
    if MapSet.member?(seen.nodes, idx) do
      {false, seen}
    else
      seen = %{seen | nodes: MapSet.put(seen.nodes, idx)}
      node = elem(ctx.nodes, idx)

      if is_map(node) do
        medium_scan_node_fields(node, depth, ctx, seen)
      else
        {false, seen}
      end
    end
  end

  defp medium_walk_node(_idx, _depth, _ctx, seen), do: {false, seen}

  defp medium_scan_node_fields(node, depth, ctx, seen) do
    checks = [
      fn s ->
        if is_nil(node["when"]),
          do: {false, s},
          else: medium_scan_expr_slot(node["when"], 0, ctx, s)
      end,
      fn s ->
        if is_nil(node["onPress"]),
          do: {false, s},
          else: medium_scan_handler(node["onPress"], ctx, s)
      end,
      fn s ->
        if is_nil(node["onChange"]),
          do: {false, s},
          else: medium_scan_handler(node["onChange"], ctx, s)
      end,
      fn s ->
        if is_nil(node["props"]),
          do: {false, s},
          else: medium_scan_props(node["props"], 0, ctx, s)
      end,
      fn s -> medium_scan_match_cases(node, depth, ctx, s) end,
      fn s -> medium_scan_each(node["each"], depth, ctx, s) end,
      fn s ->
        medium_any_reduce(node["children"] || [], s, fn child_idx, acc ->
          medium_walk_node(child_idx, depth + 1, ctx, acc)
        end)
      end
    ]

    medium_any_reduce(checks, seen, fn check, acc -> check.(acc) end)
  end

  defp medium_scan_match_cases(%{"type" => "Match", "cases" => cases}, depth, ctx, seen)
       when is_map(cases) do
    if Map.has_key?(cases, "medium") do
      {true, seen}
    else
      targets =
        cases
        |> Map.values()
        |> Enum.flat_map(fn
          list when is_list(list) -> list
          idx when is_integer(idx) -> [idx]
          _ -> []
        end)

      medium_any_reduce(targets, seen, fn child_idx, acc ->
        medium_walk_node(child_idx, depth + 1, ctx, acc)
      end)
    end
  end

  defp medium_scan_match_cases(_node, _depth, _ctx, seen), do: {false, seen}

  defp medium_scan_each(%{} = each, depth, ctx, seen) do
    checks = [
      fn s ->
        if is_nil(each["listExpr"]),
          do: {false, s},
          else: medium_scan_expr_slot(each["listExpr"], 0, ctx, s)
      end,
      fn s ->
        if is_integer(each["templateNode"]),
          do: medium_walk_node(each["templateNode"], depth + 1, ctx, s),
          else: {false, s}
      end
    ]

    medium_any_reduce(checks, seen, fn check, acc -> check.(acc) end)
  end

  defp medium_scan_each(_each, _depth, _ctx, seen), do: {false, seen}

  defp medium_scan_props(_val, depth, _ctx, seen) when depth > @max_expr_depth, do: {false, seen}

  defp medium_scan_props(%{"$expr" => slot}, _depth, ctx, seen) do
    medium_scan_expr_slot(slot, 0, ctx, seen)
  end

  defp medium_scan_props(%{} = map, depth, ctx, seen) do
    medium_any_reduce(Map.values(map), seen, fn v, acc ->
      medium_scan_props(v, depth + 1, ctx, acc)
    end)
  end

  defp medium_scan_props(list, depth, ctx, seen) when is_list(list) do
    medium_any_reduce(list, seen, fn item, acc ->
      medium_scan_props(item, depth + 1, ctx, acc)
    end)
  end

  defp medium_scan_props(_val, _depth, _ctx, seen), do: {false, seen}

  defp medium_scan_handler(h_idx, ctx, seen)
       when is_integer(h_idx) and h_idx >= 0 and h_idx < tuple_size(ctx.handlers) do
    if MapSet.member?(seen.handlers, h_idx) do
      {false, seen}
    else
      seen = %{seen | handlers: MapSet.put(seen.handlers, h_idx)}
      ops = elem(ctx.handlers, h_idx)

      if is_list(ops) do
        medium_any_reduce(ops, seen, fn op, acc -> medium_scan_handler_op(op, ctx, acc) end)
      else
        {false, seen}
      end
    end
  end

  defp medium_scan_handler(_h_idx, _ctx, seen), do: {false, seen}

  defp medium_scan_handler_op(["set", _k, val_slot | _], ctx, seen) do
    medium_scan_expr_slot(val_slot, 0, ctx, seen)
  end

  defp medium_scan_handler_op(["inc", _k | rest], ctx, seen) do
    slots = rest |> Enum.take(3) |> Enum.reject(&is_nil/1)

    medium_any_reduce(slots, seen, fn slot, acc ->
      medium_scan_expr_slot(slot, 0, ctx, acc)
    end)
  end

  defp medium_scan_handler_op([op, arg_slot | _], ctx, seen)
       when op in ["copy", "request", "openUrl"] do
    medium_scan_expr_slot(arg_slot, 0, ctx, seen)
  end

  defp medium_scan_handler_op(_op, _ctx, seen), do: {false, seen}

  defp medium_scan_expr_id(id, depth, ctx, seen)
       when is_integer(id) and depth <= @max_expr_depth and id >= 0 and id < tuple_size(ctx.exprs) do
    if MapSet.member?(seen.exprs, id) do
      {false, seen}
    else
      seen = %{seen | exprs: MapSet.put(seen.exprs, id)}
      medium_scan_inline_expr(elem(ctx.exprs, id), depth + 1, ctx, seen)
    end
  end

  defp medium_scan_expr_id(_id, _depth, _ctx, seen), do: {false, seen}

  defp medium_scan_expr_slot(_slot, depth, _ctx, seen) when depth > @max_expr_depth,
    do: {false, seen}

  defp medium_scan_expr_slot(id, depth, ctx, seen) when is_integer(id) do
    medium_scan_expr_id(id, depth, ctx, seen)
  end

  defp medium_scan_expr_slot(expr, depth, ctx, seen) do
    medium_scan_inline_expr(expr, depth, ctx, seen)
  end

  defp medium_scan_inline_expr(_expr, depth, _ctx, seen) when depth > @max_expr_depth,
    do: {false, seen}

  defp medium_scan_inline_expr(%{"$expr" => slot}, depth, ctx, seen) do
    medium_scan_expr_slot(slot, depth + 1, ctx, seen)
  end

  defp medium_scan_inline_expr(["const" | _], _depth, _ctx, seen), do: {false, seen}

  defp medium_scan_inline_expr(["ref", id | _], depth, ctx, seen) when is_integer(id) do
    medium_scan_expr_id(id, depth + 1, ctx, seen)
  end

  defp medium_scan_inline_expr([op, a, b | rest], depth, ctx, seen) when op in ["eq", "neq"] do
    explicit? =
      (deref_size_env?(a, ctx.exprs) and
         deref_const_string(b, ctx.exprs, ctx.consts) == "medium") or
        (deref_size_env?(b, ctx.exprs) and
           deref_const_string(a, ctx.exprs, ctx.consts) == "medium")

    if explicit? do
      {true, seen}
    else
      medium_any_reduce([a, b | rest], seen, fn arg, acc ->
        medium_scan_inline_expr(arg, depth + 1, ctx, acc)
      end)
    end
  end

  defp medium_scan_inline_expr([op, list_arg, cb_arg | rest], depth, ctx, seen)
       when op in ["filter", "map", "sortBy"] do
    steps = [
      fn s -> medium_scan_inline_expr(list_arg, depth + 1, ctx, s) end,
      fn s -> medium_scan_expr_slot(cb_arg, depth + 1, ctx, s) end,
      fn s ->
        medium_any_reduce(rest, s, fn arg, acc ->
          medium_scan_inline_expr(arg, depth + 1, ctx, acc)
        end)
      end
    ]

    medium_any_reduce(steps, seen, fn step, acc -> step.(acc) end)
  end

  defp medium_scan_inline_expr([_op | args], depth, ctx, seen) when is_list(args) do
    medium_any_reduce(args, seen, fn arg, acc ->
      medium_scan_inline_expr(arg, depth + 1, ctx, acc)
    end)
  end

  defp medium_scan_inline_expr(_expr, _depth, _ctx, seen), do: {false, seen}

  defp medium_any_reduce(enum, seen, fun) do
    Enum.reduce_while(enum, {false, seen}, fn item, {false, acc_seen} ->
      case fun.(item, acc_seen) do
        {true, next_seen} -> {:halt, {true, next_seen}}
        {false, next_seen} -> {:cont, {false, next_seen}}
      end
    end)
  end

  defp deref_cir_expr(expr, exprs_tuple, hops \\ 0)

  defp deref_cir_expr(["ref", id], exprs_tuple, hops)
       when is_integer(id) and id >= 0 and id < tuple_size(exprs_tuple) and hops < 8 do
    deref_cir_expr(elem(exprs_tuple, id), exprs_tuple, hops + 1)
  end

  defp deref_cir_expr(expr, _exprs_tuple, _hops), do: expr

  defp deref_size_env?(expr, exprs_tuple) do
    deref_cir_expr(expr, exprs_tuple) == ["env", "size"]
  end

  defp deref_const_string(expr, exprs_tuple, consts_tuple) do
    case deref_cir_expr(expr, exprs_tuple) do
      s when is_binary(s) ->
        s

      ["const", idx] when is_integer(idx) and idx >= 0 and idx < tuple_size(consts_tuple) ->
        case elem(consts_tuple, idx) do
          s when is_binary(s) -> s
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp normalize_view_size("regular"), do: "small"
  defp normalize_view_size(s), do: s

  defp view_size_matches?(actual, candidate, has_explicit_medium?)
       when is_binary(actual) and is_binary(candidate) do
    norm = normalize_view_size(candidate)

    cond do
      actual == norm -> true
      actual == "medium" and not has_explicit_medium? and norm == "small" -> true
      true -> false
    end
  end

  defp eval_exprs_topological(exprs, eval_ctx) do
    {table, _} =
      Enum.reduce(exprs, {%{}, 0}, fn expr, {acc, idx} ->
        val = eval_size_expr_fast(expr, acc, eval_ctx)
        {Map.put(acc, idx, val), idx + 1}
      end)

    table
  end

  defp eval_size_expr_fast(["env", "size"], _table, eval_ctx), do: {:known, eval_ctx.size}

  defp eval_size_expr_fast(["const", idx], _table, eval_ctx)
       when is_integer(idx) and idx >= 0 and idx < tuple_size(eval_ctx.consts),
       do: {:known, elem(eval_ctx.consts, idx)}

  defp eval_size_expr_fast(["ref", id], table, _eval_ctx) when is_integer(id),
    do: Map.get(table, id, :unknown)

  defp eval_size_expr_fast(v, _table, _eval_ctx)
       when is_nil(v) or is_boolean(v) or is_number(v) or is_binary(v),
       do: {:known, v}

  defp eval_size_expr_fast([op, a, b], table, eval_ctx) when op in ["eq", "neq"] do
    case {eval_size_expr_fast(a, table, eval_ctx), eval_size_expr_fast(b, table, eval_ctx)} do
      {{:known, x}, {:known, y}} ->
        same =
          cond do
            deref_size_env?(a, eval_ctx.exprs) and is_binary(y) ->
              view_size_matches?(eval_ctx.size, y, eval_ctx.explicit_medium?)

            deref_size_env?(b, eval_ctx.exprs) and is_binary(x) ->
              view_size_matches?(eval_ctx.size, x, eval_ctx.explicit_medium?)

            true ->
              x === y
          end

        {:known, if(op == "eq", do: same, else: not same)}

      _ ->
        :unknown
    end
  end

  defp eval_size_expr_fast(["includes", hay, needle], table, eval_ctx) do
    case {eval_size_expr_fast(hay, table, eval_ctx), eval_size_expr_fast(needle, table, eval_ctx)} do
      {{:known, h}, {:known, n}} when is_list(h) ->
        {:known, Enum.any?(Enum.take(h, 256), &(&1 === n))}

      {{:known, h}, {:known, n}} ->
        {:known, String.contains?(summary_to_str(h), summary_to_str(n))}

      _ ->
        :unknown
    end
  end

  defp eval_size_expr_fast(["concat" | parts], table, eval_ctx) do
    Enum.reduce_while(parts, {:known, []}, fn part, {:known, acc} ->
      case eval_size_expr_fast(part, table, eval_ctx) do
        {:known, v} -> {:cont, {:known, [summary_to_str(v) | acc]}}
        _ -> {:halt, :unknown}
      end
    end)
    |> case do
      {:known, chunks_rev} ->
        joined = chunks_rev |> Enum.reverse() |> IO.iodata_to_binary()
        {:known, String.slice(joined, 0, @max_summary_chars)}

      _ ->
        :unknown
    end
  end

  defp eval_size_expr_fast(["not", a], table, eval_ctx) do
    case eval_size_expr_fast(a, table, eval_ctx) do
      {:known, x} -> {:known, not cir_truthy?(x)}
      :truthy -> {:known, false}
      :falsy -> {:known, true}
      :unknown -> :unknown
    end
  end

  defp eval_size_expr_fast(["and" | args], table, eval_ctx) do
    Enum.reduce_while(args, {:known, true}, fn arg, acc ->
      case eval_size_expr_fast(arg, table, eval_ctx) do
        {:known, v} ->
          if cir_truthy?(v), do: {:cont, acc}, else: {:halt, {:known, false}}

        :truthy ->
          {:cont, acc}

        :falsy ->
          {:halt, {:known, false}}

        :unknown ->
          {:cont, :unknown}
      end
    end)
  end

  defp eval_size_expr_fast(["or" | args], table, eval_ctx) do
    Enum.reduce_while(args, {:known, false}, fn arg, acc ->
      case eval_size_expr_fast(arg, table, eval_ctx) do
        {:known, v} ->
          if cir_truthy?(v), do: {:halt, {:known, true}}, else: {:cont, acc}

        :truthy ->
          {:halt, {:known, true}}

        :falsy ->
          {:cont, acc}

        :unknown ->
          {:cont, :unknown}
      end
    end)
  end

  defp eval_size_expr_fast(["andVal", a, b], table, eval_ctx) do
    case eval_size_expr_fast(a, table, eval_ctx) do
      {:known, v} ->
        if cir_truthy?(v), do: eval_size_expr_fast(b, table, eval_ctx), else: {:known, v}

      :truthy ->
        eval_size_expr_fast(b, table, eval_ctx)

      :falsy ->
        :falsy

      :unknown ->
        case eval_size_expr_fast(b, table, eval_ctx) do
          {:known, v} -> if cir_truthy?(v), do: :unknown, else: :falsy
          :falsy -> :falsy
          _ -> :unknown
        end
    end
  end

  defp eval_size_expr_fast(["orVal", a, b], table, eval_ctx) do
    case eval_size_expr_fast(a, table, eval_ctx) do
      {:known, v} ->
        if cir_truthy?(v), do: {:known, v}, else: eval_size_expr_fast(b, table, eval_ctx)

      :falsy ->
        eval_size_expr_fast(b, table, eval_ctx)

      :truthy ->
        :truthy

      :unknown ->
        case eval_size_expr_fast(b, table, eval_ctx) do
          {:known, v} -> if cir_truthy?(v), do: :truthy, else: :unknown
          :truthy -> :truthy
          _ -> :unknown
        end
    end
  end

  defp eval_size_expr_fast(["plus", a, b], table, eval_ctx) do
    case {eval_size_expr_fast(a, table, eval_ctx), eval_size_expr_fast(b, table, eval_ctx)} do
      {{:known, x}, {:known, y}} when is_binary(x) or is_binary(y) ->
        {:known, String.slice(summary_to_str(x) <> summary_to_str(y), 0, @max_summary_chars)}

      {{:known, x}, {:known, y}} when is_number(x) and is_number(y) ->
        try do
          {:known, x + y}
        rescue
          ArithmeticError -> :unknown
        end

      _ ->
        :unknown
    end
  end

  defp eval_size_expr_fast(["if", c, t, e], table, eval_ctx) do
    case eval_size_expr_fast(c, table, eval_ctx) do
      {:known, v} ->
        if cir_truthy?(v),
          do: eval_size_expr_fast(t, table, eval_ctx),
          else: eval_size_expr_fast(e, table, eval_ctx)

      :truthy ->
        eval_size_expr_fast(t, table, eval_ctx)

      :falsy ->
        eval_size_expr_fast(e, table, eval_ctx)

      :unknown ->
        :unknown
    end
  end

  defp eval_size_expr_fast(_, _table, _eval_ctx), do: :unknown

  defp cir_truthy?(false), do: false
  defp cir_truthy?(nil), do: false
  defp cir_truthy?(0), do: false
  defp cir_truthy?(+0.0), do: false
  defp cir_truthy?(""), do: false
  defp cir_truthy?(_), do: true

  defp expr_val_visible?({:known, v}), do: cir_truthy?(v)
  defp expr_val_visible?(:truthy), do: true
  defp expr_val_visible?(:falsy), do: false
  defp expr_val_visible?(:unknown), do: true

  defp count_nodes_for_size(idx, nodes_tuple, eval_table, eval_ctx, in_stack, memo)
       when is_integer(idx) and idx >= 0 and idx < tuple_size(nodes_tuple) do
    cond do
      Map.has_key?(memo, idx) ->
        {Map.fetch!(memo, idx), memo}

      MapSet.member?(in_stack, idx) ->
        {@zero_tile_counts, memo}

      true ->
        node = elem(nodes_tuple, idx)

        if not node_visible_for_size?(node, eval_table, eval_ctx) do
          {@zero_tile_counts, Map.put(memo, idx, @zero_tile_counts)}
        else
          self_counts = node_self_counts(node)
          next_stack = MapSet.put(in_stack, idx)

          {children_counts, memo} =
            case node["type"] do
              "Match" ->
                cases = node["cases"] || %{}
                target = match_case_for_size(cases, eval_ctx.size) |> List.wrap()
                sum_children_counts(target, nodes_tuple, eval_table, eval_ctx, next_stack, memo)

              "Tabs" ->
                max_children_counts(
                  node["children"] || [],
                  nodes_tuple,
                  eval_table,
                  eval_ctx,
                  next_stack,
                  memo
                )

              _ ->
                sum_children_counts(
                  node["children"] || [],
                  nodes_tuple,
                  eval_table,
                  eval_ctx,
                  next_stack,
                  memo
                )
            end

          total = add_tile_counts(self_counts, children_counts)
          {total, Map.put(memo, idx, total)}
        end
    end
  end

  defp count_nodes_for_size(_idx, _nodes_tuple, _eval_table, _eval_ctx, _in_stack, memo),
    do: {@zero_tile_counts, memo}

  defp node_visible_for_size?(node, eval_table, eval_ctx) do
    case node["when"] do
      nil ->
        true

      expr_id when is_integer(expr_id) ->
        eval_table |> Map.get(expr_id, :unknown) |> expr_val_visible?()

      inline_expr ->
        inline_expr |> eval_size_expr_fast(eval_table, eval_ctx) |> expr_val_visible?()
    end
  end

  defp node_self_counts(%{"type" => "Metric"}), do: %{@zero_tile_counts | metrics: 1}
  defp node_self_counts(%{"type" => "Button"}), do: %{@zero_tile_counts | actions: 1}
  defp node_self_counts(%{"type" => "Item"}), do: %{@zero_tile_counts | list_items: 1}
  defp node_self_counts(_), do: @zero_tile_counts

  defp sum_children_counts(children, nodes_tuple, eval_table, eval_ctx, in_stack, memo) do
    Enum.reduce(children, {@zero_tile_counts, memo}, fn child_idx, {acc, acc_memo} ->
      {child_counts, next_memo} =
        count_nodes_for_size(child_idx, nodes_tuple, eval_table, eval_ctx, in_stack, acc_memo)

      {add_tile_counts(acc, child_counts), next_memo}
    end)
  end

  defp max_children_counts(children, nodes_tuple, eval_table, eval_ctx, in_stack, memo) do
    Enum.reduce(children, {@zero_tile_counts, memo}, fn child_idx, {acc, acc_memo} ->
      {child_counts, next_memo} =
        count_nodes_for_size(child_idx, nodes_tuple, eval_table, eval_ctx, in_stack, acc_memo)

      {max_tile_counts(acc, child_counts), next_memo}
    end)
  end

  defp add_tile_counts(a, b) do
    %{
      metrics: min(a.metrics + b.metrics, @max_tile_count_cap),
      list_items: min(a.list_items + b.list_items, @max_tile_count_cap),
      actions: min(a.actions + b.actions, @max_tile_count_cap)
    }
  end

  defp max_tile_counts(a, b) do
    %{
      metrics: max(a.metrics, b.metrics),
      list_items: max(a.list_items, b.list_items),
      actions: max(a.actions, b.actions)
    }
  end

  # Single source of truth parity with viewTree.ts MATCH_CASE_FALLBACK.
  defp match_case_for_size(cases, "small") when is_map(cases) do
    Enum.find_value(["small", "regular", "default"], &Map.get(cases, &1))
  end

  defp match_case_for_size(cases, "medium") when is_map(cases) do
    Enum.find_value(["medium", "regular", "small", "default", "large"], &Map.get(cases, &1))
  end

  defp match_case_for_size(cases, "large") when is_map(cases) do
    Enum.find_value(["large", "default"], &Map.get(cases, &1))
  end

  defp match_case_for_size(cases, "expanded") when is_map(cases) do
    Enum.find_value(["expanded", "default", "large"], &Map.get(cases, &1))
  end

  defp match_case_for_size(cases, "chat") when is_map(cases) do
    Enum.find_value(["chat", "default", "expanded", "large"], &Map.get(cases, &1))
  end

  defp match_case_for_size(cases, size_val) when is_map(cases) do
    Map.get(cases, size_val, Map.get(cases, "default"))
  end

  defp match_case_for_size(_cases, _size_val), do: nil

  # ============================================================================
  # P0-5: Full Trust-Boundary Validator (`validate_cir/1`)
  # ============================================================================

  @doc """
  Authoritative trust-boundary validator for untrusted `CIR v1` JSON payloads.
  Matches PR 1 `validateCirPayload` and enforces all security & complexity caps.

  Options:
  - `:home_widget` — when `true`, also enforces `$size == "small"` (legacy `"regular"`) tile budgets.
  """
  @spec validate_cir(term(), keyword()) :: :ok | compile_error()
  def validate_cir(payload, opts \\ [])

  def validate_cir(payload, opts) when is_map(payload) and is_list(opts) do
    home_widget? = Keyword.get(opts, :home_widget, false) == true

    with :ok <- validate_cir_header(payload),
         :ok <- validate_cir_tables(payload),
         :ok <- validate_cir_data_and_state(payload),
         :ok <- validate_cir_exprs(payload["exprs"]),
         :ok <- validate_cir_handlers(payload["handlers"], length(payload["exprs"])),
         :ok <- validate_cir_nodes(payload),
         :ok <- maybe_check_small_budget(payload, home_widget?),
         :ok <- check_total_payload_bytes(payload) do
      :ok
    end
  end

  def validate_cir(_, _opts) do
    {:error, "payload", "CIR v1 payload must be a JSON object", "Pass a valid CIR v1 object"}
  end

  defp validate_cir_header(p) do
    cond do
      p["version"] != @cir_version ->
        {:error, "version", "CIR v1 requires version #{@cir_version}",
         "Set version to #{@cir_version}"}

      p["format"] != @cir_format ->
        {:error, "format", "CIR v1 requires format \"#{@cir_format}\"",
         "Set format to \"#{@cir_format}\""}

      not is_binary(p["summary"]) or String.trim(p["summary"]) == "" or
          String.length(p["summary"]) > @max_summary_chars ->
        {:error, "summary", "CIR v1 summary must be 1..#{@max_summary_chars} characters",
         "Provide a standalone plain-text summary"}

      Map.has_key?(p, "clock") and p["clock"] not in @valid_clocks ->
        {:error, "clock", "Invalid CIR clock mode", "Use \"none\", \"1m\", or \"1s\""}

      not is_nil(p["title"]) and
          (not is_binary(p["title"]) or String.length(p["title"]) > @max_title_chars) ->
        {:error, "title", "CIR title must be a string <= #{@max_title_chars} chars",
         "Shorten title"}

      true ->
        :ok
    end
  end

  defp validate_cir_tables(p) do
    consts = p["consts"]
    exprs = p["exprs"]
    handlers = p["handlers"]
    nodes = p["nodes"]
    root = p["root"]

    cond do
      not is_list(consts) or length(consts) > @max_consts ->
        {:error, "consts", "consts must be a list of <= #{@max_consts} entries",
         "Reduce constants"}

      contains_forbidden_key?(consts) ->
        {:error, "consts", "consts contains forbidden prototype key",
         "Remove __proto__/constructor/prototype"}

      not is_list(exprs) or length(exprs) > @max_exprs ->
        {:error, "exprs", "exprs must be a list of <= #{@max_exprs} entries",
         "Reduce expressions"}

      not is_list(handlers) or length(handlers) > @max_handlers ->
        {:error, "handlers", "handlers must be a list of <= #{@max_handlers} entries",
         "Reduce handlers"}

      not is_list(nodes) or nodes == [] or length(nodes) > @max_nodes ->
        {:error, "nodes", "nodes must be a non-empty list of <= #{@max_nodes} nodes",
         "Reduce nodes"}

      not is_integer(root) or root < 0 or root >= length(nodes) ->
        {:error, "root", "root node index out of bounds", "Set root to a valid node index"}

      true ->
        :ok
    end
  end

  defp validate_cir_data_and_state(p) do
    data = p["data"]
    state = p["state"]

    cond do
      not is_map(data) ->
        {:error, "data", "CIR data must be an object", "Set data to a JSON object"}

      contains_forbidden_key?(data) ->
        {:error, "data", "CIR data contains forbidden prototype key",
         "Remove __proto__/constructor/prototype"}

      not is_map(state) or map_size(state) > @max_state_keys ->
        {:error, "state", "CIR state must be an object with <= #{@max_state_keys} keys",
         "Reduce state keys"}

      contains_forbidden_key?(state) ->
        {:error, "state", "CIR state contains forbidden prototype key",
         "Remove __proto__/constructor/prototype"}

      true ->
        with :ok <- check_data_bytes(data),
             :ok <- validate_data_people_srcs(data),
             :ok <- validate_data_people_srcs(state),
             :ok <- validate_state_slots(state),
             :ok <- check_state_bytes(state) do
          :ok
        end
    end
  end

  @doc """
  Recursively sanitizes any `{name, src}` person objects inside `term` (regardless
  of enclosing key name: `people`, `assignees`, `owner`, `state`, etc.).
  When `"src"` is `nil`, `""`, or not a safe media URL, silently deletes `"src"`
  and preserves `"name"` instead of failing the whole card. Fails closed on depth > 16.
  """
  @spec sanitize_person_srcs(term()) :: {:ok, term()} | {:error, :depth_exceeded}
  def sanitize_person_srcs(term), do: do_sanitize_person_srcs(term, 0)

  defp do_sanitize_person_srcs(_val, depth) when depth > 16, do: {:error, :depth_exceeded}

  defp do_sanitize_person_srcs(map, depth) when is_map(map) do
    map =
      if Map.has_key?(map, "name") and Map.has_key?(map, "src") do
        case Map.get(map, "src") do
          src when is_binary(src) ->
            cond do
              String.trim(src) == "" -> Map.delete(map, "src")
              not url_or_path_like?(src) -> map
              safe_media_src?(src) -> map
              true -> Map.delete(map, "src")
            end

          _ ->
            Map.delete(map, "src")
        end
      else
        map
      end

    Enum.reduce_while(map, {:ok, %{}}, fn {k, v}, {:ok, acc} ->
      if is_map(v) or is_list(v) do
        case do_sanitize_person_srcs(v, depth + 1) do
          {:ok, clean_v} -> {:cont, {:ok, Map.put(acc, k, clean_v)}}
          err -> {:halt, err}
        end
      else
        {:cont, {:ok, Map.put(acc, k, v)}}
      end
    end)
  end

  defp do_sanitize_person_srcs(list, depth) when is_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      if is_map(item) or is_list(item) do
        case do_sanitize_person_srcs(item, depth + 1) do
          {:ok, clean_item} -> {:cont, {:ok, [clean_item | acc]}}
          err -> {:halt, err}
        end
      else
        {:cont, {:ok, [item | acc]}}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp do_sanitize_person_srcs(other, _depth), do: {:ok, other}

  @doc "Validates any `{name, src}` objects nested inside CIR `data`/`state` (fail-closed past depth 16)."
  @spec validate_data_people_srcs(term()) :: :ok | compile_error()
  def validate_data_people_srcs(data), do: walk_data_people_srcs(data, 0)

  defp walk_data_people_srcs(_val, depth) when depth > 16 do
    {:error, "data", "CIR data exceeds maximum nesting depth of 16",
     "Flatten nested objects in data"}
  end

  defp walk_data_people_srcs(map, depth) when is_map(map) do
    with :ok <- check_person_src_map(map) do
      Enum.reduce_while(map, :ok, fn
        {_k, v}, :ok when is_map(v) or is_list(v) ->
          case walk_data_people_srcs(v, depth + 1) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end

        _, :ok ->
          {:cont, :ok}
      end)
    end
  end

  defp walk_data_people_srcs(list, depth) when is_list(list) do
    Enum.reduce_while(list, :ok, fn item, :ok ->
      if is_map(item) or is_list(item) do
        case walk_data_people_srcs(item, depth + 1) do
          :ok -> {:cont, :ok}
          err -> {:halt, err}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp walk_data_people_srcs(_other, _depth), do: :ok

  defp url_or_path_like?(src) when is_binary(src) do
    String.contains?(src, [":", "/", "\\"])
  end

  defp check_person_src_map(%{"name" => _, "src" => src}) do
    cond do
      is_binary(src) and String.trim(src) != "" and not url_or_path_like?(src) ->
        :ok

      is_binary(src) and safe_media_src?(src) ->
        :ok

      true ->
        {:error, "data",
         "CIR data person `src` must be a safe /v1/comma/cas/ui/..., /cas/..., /blobs/..., /media/..., cas:, or public https:// URL",
         "Replace or omit unsafe avatar URL"}
    end
  end

  defp check_person_src_map(_map), do: :ok

  defp validate_state_slots(state) do
    Enum.reduce_while(state, :ok, fn {k, slot}, :ok ->
      cond do
        not is_binary(k) or MapSet.member?(@forbidden_keys, k) or
            not Regex.match?(@state_key_re, k) ->
          {:halt,
           {:error, "state", "Invalid CIR state key `#{inspect(k)}`",
            "Use alphanumeric state keys"}}

        not is_map(slot) or slot["type"] not in @valid_slot_types ->
          {:halt,
           {:error, "state", "Invalid state slot definition for `#{k}`",
            "Provide valid type/init"}}

        true ->
          {:cont, :ok}
      end
    end)
  end

  defp validate_cir_exprs(exprs) do
    total = length(exprs)

    exprs
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, %{}}, fn {expr, idx}, {:ok, depths} ->
      case validate_expr_entry(expr, idx, total, 0) do
        :ok ->
          real_depth = compute_expr_vm_depth(expr, depths)

          if real_depth > @max_expr_depth do
            {:halt,
             {:error, "exprs",
              "CIR expression exceeds VM depth budget #{@max_expr_depth} across ref jumps",
              "Simplify expressions"}}
          else
            {:cont, {:ok, Map.put(depths, idx, real_depth)}}
          end

        err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, _depths} -> :ok
      err -> err
    end
  end

  defp validate_expr_entry(_expr, _cur_idx, _total, depth) when depth > @max_expr_depth do
    {:error, "exprs", "CIR expression exceeds depth budget #{@max_expr_depth}",
     "Simplify expressions"}
  end

  defp validate_expr_entry(v, _cur_idx, _total, _depth)
       when is_nil(v) or is_boolean(v) or is_number(v) or is_binary(v),
       do: :ok

  defp validate_expr_entry([op | args], cur_idx, total, depth) when is_binary(op) do
    cond do
      not MapSet.member?(@valid_expr_ops, op) ->
        {:error, "exprs", "Unsupported CIR expression op `#{op}`", "Use only CIR v1 ops"}

      op == "ref" ->
        case args do
          [target]
          when is_integer(target) and target >= 0 and target < total and
                 (cur_idx < 0 or target < cur_idx) ->
            :ok

          _ ->
            {:error, "exprs", "CIR cyclic, forward, or out-of-bounds expression ref",
             "Ensure acyclic expr DAG"}
        end

      op == "data" ->
        if length(args) > @max_path_segments do
          {:error, "exprs", "CIR data path exceeds #{@max_path_segments} segments",
           "Shorten data path"}
        else
          validate_no_forbidden_segments(args)
        end

      op == "state" ->
        validate_no_forbidden_segments(args)

      op == "get" ->
        case args do
          [target_expr, key_expr] ->
            if is_binary(key_expr) and MapSet.member?(@forbidden_keys, key_expr) do
              {:error, "exprs", "CIR forbidden key access in get", "Remove forbidden key"}
            else
              with :ok <- validate_expr_entry(target_expr, cur_idx, total, depth + 1),
                   :ok <- validate_expr_entry(key_expr, cur_idx, total, depth + 1) do
                :ok
              end
            end

          _ ->
            {:error, "exprs", "CIR get expects 2 arguments", "Fix get arguments"}
        end

      op in ["filter", "map", "sortBy"] ->
        validate_collection_expr_args(args, cur_idx, total, depth)

      true ->
        Enum.reduce_while(args, :ok, fn arg, :ok ->
          case validate_expr_entry(arg, cur_idx, total, depth + 1) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
        end)
    end
  end

  defp validate_expr_entry(_, _cur_idx, _total, _depth) do
    {:error, "exprs", "Malformed CIR expression entry", "Use [op, ...args] or primitive"}
  end

  defp validate_no_forbidden_segments(args) do
    if Enum.any?(args, &(is_binary(&1) and MapSet.member?(@forbidden_keys, &1))) do
      {:error, "exprs", "CIR forbidden prototype key access",
       "Remove __proto__/constructor/prototype"}
    else
      :ok
    end
  end

  defp validate_collection_expr_args([list_e, cb | rest], cur_idx, total, depth) do
    with :ok <- validate_expr_entry(list_e, cur_idx, total, depth + 1),
         :ok <- validate_callback_arg(cb, cur_idx, total, depth + 1) do
      Enum.reduce_while(rest, :ok, fn arg, :ok ->
        case validate_expr_entry(arg, cur_idx, total, depth + 1) do
          :ok -> {:cont, :ok}
          err -> {:halt, err}
        end
      end)
    end
  end

  defp validate_collection_expr_args(_, _cur_idx, _total, _depth) do
    {:error, "exprs", "CIR collection op requires list and callback", "Fix collection expression"}
  end

  defp validate_callback_arg(cb_id, cur_idx, total, _depth) when is_integer(cb_id) do
    if cb_id >= 0 and cb_id < total and (cur_idx < 0 or cb_id < cur_idx) do
      :ok
    else
      {:error, "exprs", "CIR collection callback expr ref invalid or cyclic",
       "Ensure acyclic callback ref"}
    end
  end

  defp validate_callback_arg(cb_expr, cur_idx, total, depth),
    do: validate_expr_entry(cb_expr, cur_idx, total, depth)

  defp validate_cir_handlers(handlers, expr_count) do
    Enum.reduce_while(handlers, :ok, fn h, :ok ->
      cond do
        not is_list(h) or length(h) > @max_handler_ops ->
          {:halt,
           {:error, "handlers", "CIR handler invalid or exceeds #{@max_handler_ops} ops",
            "Reduce handler ops"}}

        true ->
          case validate_handler_ops(h, expr_count) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
      end
    end)
  end

  defp validate_handler_ops(ops, expr_count) do
    Enum.reduce_while(ops, :ok, fn
      [op | args], :ok when is_binary(op) ->
        cond do
          not MapSet.member?(@valid_handler_ops, op) ->
            {:halt,
             {:error, "handlers", "Unsupported CIR handler op `#{op}`", "Use CIR v1 handler ops"}}

          op in ["set", "toggle", "inc"] ->
            case args do
              [key | rest_args] when is_binary(key) ->
                if MapSet.member?(@forbidden_keys, key) or not Regex.match?(@state_key_re, key) do
                  {:halt,
                   {:error, "handlers", "CIR handler targets invalid state key `#{key}`",
                    "Use a valid state key"}}
                else
                  case validate_handler_expr_refs(rest_args, expr_count) do
                    :ok -> {:cont, :ok}
                    err -> {:halt, err}
                  end
                end

              _ ->
                {:halt,
                 {:error, "handlers", "CIR handler op `#{op}` missing state key", "Fix handler"}}
            end

          op == "openUrl" ->
            case args do
              [url] when is_binary(url) ->
                if safe_https_url?(url),
                  do: {:cont, :ok},
                  else:
                    {:halt,
                     {:error, "handlers", "CIR openUrl requires safe https:// URL",
                      "Use https://"}}

              [ref] ->
                case validate_handler_expr_refs([ref], expr_count) do
                  :ok -> {:cont, :ok}
                  err -> {:halt, err}
                end

              _ ->
                {:halt, {:error, "handlers", "CIR openUrl expects 1 argument", "Fix openUrl"}}
            end

          op in ["copy", "request"] ->
            case args do
              [ref] ->
                case validate_handler_expr_refs([ref], expr_count) do
                  :ok -> {:cont, :ok}
                  err -> {:halt, err}
                end

              _ ->
                {:halt, {:error, "handlers", "CIR #{op} expects 1 argument", "Fix #{op}"}}
            end

          op in ["expand", "refresh"] ->
            if args == [] do
              {:cont, :ok}
            else
              {:halt,
               {:error, "handlers", "CIR #{op} expects 0 arguments",
                "Remove arguments from #{op}"}}
            end
        end

      _, :ok ->
        {:halt, {:error, "handlers", "Malformed CIR handler op", "Use [op, ...args]"}}
    end)
  end

  defp validate_handler_expr_refs(refs, expr_count) do
    Enum.reduce_while(refs, :ok, fn ref, :ok ->
      cond do
        is_integer(ref) ->
          if ref >= 0 and ref < expr_count do
            {:cont, :ok}
          else
            {:halt,
             {:error, "handlers",
              "CIR handler exprRef #{ref} out of bounds (0..#{expr_count - 1})",
              "Intern numeric literals into exprs and reference valid expr indices"}}
          end

        true ->
          case validate_expr_entry(ref, -1, expr_count, 0) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
      end
    end)
  end

  defp validate_cir_nodes(p) do
    nodes = p["nodes"]
    nodes_tuple = List.to_tuple(nodes)
    expr_count = length(p["exprs"])
    handler_count = length(p["handlers"])
    state_map = p["state"] || %{}

    case walk_validate_node(
           p["root"],
           nodes_tuple,
           expr_count,
           handler_count,
           state_map,
           0,
           false,
           MapSet.new(),
           0
         ) do
      {:ok, _visited} -> :ok
      {:error, _, _, _} = err -> err
    end
  end

  defp walk_validate_node(_idx, _nodes, _ec, _hc, _state, depth, _in_each?, _in_stack, _visited)
       when depth > @max_depth do
    {:error, "nodes", "CIR tree exceeds depth budget #{@max_depth}", "Flatten component nesting"}
  end

  defp walk_validate_node(idx, nodes, ec, hc, state, depth, in_each?, in_stack, visited) do
    total = tuple_size(nodes)

    cond do
      not is_integer(idx) or idx < 0 or idx >= total ->
        {:error, "nodes", "CIR node index out of bounds", "Fix node child reference"}

      MapSet.member?(in_stack, idx) ->
        {:error, "nodes", "CIR node graph contains a cycle", "Remove cyclic node references"}

      visited + 1 > @max_nodes ->
        {:error, "nodes", "CIR tree exceeds node budget #{@max_nodes}", "Reduce node count"}

      true ->
        node = elem(nodes, idx)

        with :ok <- validate_single_node(node, ec, hc, state, in_each?) do
          in_stack = MapSet.put(in_stack, idx)
          visited = visited + 1
          next_in_each? = in_each? or not is_nil(node["each"])

          child_indices =
            List.wrap(node["children"]) ++
              case node["each"] do
                %{"templateNode" => tpl} -> [tpl]
                _ -> []
              end ++
              case node["cases"] do
                %{} = cases ->
                  cases
                  |> Map.values()
                  |> Enum.flat_map(&List.wrap/1)

                _ ->
                  []
              end

          Enum.reduce_while(child_indices, {:ok, visited}, fn c_idx, {:ok, vis} ->
            case walk_validate_node(
                   c_idx,
                   nodes,
                   ec,
                   hc,
                   state,
                   depth + 1,
                   next_in_each?,
                   in_stack,
                   vis
                 ) do
              {:ok, next_vis} -> {:cont, {:ok, next_vis}}
              err -> {:halt, err}
            end
          end)
        end
    end
  end

  defp validate_single_node(%{"type" => type} = node, ec, hc, state, in_each?)
       when is_binary(type) do
    cond do
      not MapSet.member?(@valid_node_kinds, type) ->
        {:error, "nodes", "Invalid CIR node type `#{type}`",
         "Use PascalCase CIR v1 component names"}

      not is_nil(node["onPress"]) and
          (not is_integer(node["onPress"]) or node["onPress"] < 0 or node["onPress"] >= hc) ->
        {:error, "nodes", "CIR node onPress handler index out of bounds", "Fix handler index"}

      not is_nil(node["onChange"]) and
          (not is_integer(node["onChange"]) or node["onChange"] < 0 or node["onChange"] >= hc) ->
        {:error, "nodes", "CIR node onChange handler index out of bounds", "Fix handler index"}

      not is_nil(node["when"]) and not valid_expr_ref?(node["when"], ec) ->
        {:error, "nodes", "CIR node when expression ref invalid", "Fix when expression"}

      not is_nil(node["each"]) and in_each? ->
        {:error, "nodes", "Nested `each` loops are not supported in CIR v1",
         "Flatten nested list templates"}

      not is_nil(node["each"]) and not valid_each_spec?(node["each"], ec) ->
        {:error, "nodes", "CIR node `each` spec requires valid `listExpr` and `templateNode`",
         "Fix List each specification"}

      true ->
        validate_node_props(type, node["props"] || %{}, ec, state)
    end
  end

  defp validate_single_node(_, _ec, _hc, _state, _in_each?) do
    {:error, "nodes", "CIR node must be an object with a string `type`", "Fix node object"}
  end

  defp valid_each_spec?(%{"listExpr" => list_expr, "templateNode" => tpl}, ec)
       when is_integer(tpl),
       do: valid_expr_ref?(list_expr, ec)

  defp valid_each_spec?(_, _ec), do: false

  defp valid_expr_ref?(id, ec) when is_integer(id), do: id >= 0 and id < ec
  defp valid_expr_ref?(expr, ec), do: validate_expr_entry(expr, -1, ec, 0) == :ok

  defp validate_node_props(type, props, ec, state) when is_map(props) do
    allowed = Map.fetch!(@allowed_props, type)

    with :ok <- check_allowed_props(type, props, allowed),
         :ok <- check_props_recursive(props, ec, 0),
         :ok <- check_bind_prop(props, state),
         :ok <- check_special_component_props(type, props) do
      :ok
    end
  end

  defp validate_node_props(_type, _props, _ec, _state),
    do: {:error, "props", "CIR node props must be an object", "Fix node props"}

  defp check_allowed_props(type, props, allowed) do
    case Enum.find(Map.keys(props), &(not MapSet.member?(allowed, &1))) do
      nil ->
        :ok

      bad ->
        {:error, "props", "Disallowed prop `#{bad}` on CIR node `#{type}`",
         "Remove disallowed prop"}
    end
  end

  defp check_props_recursive(_val, _ec, depth) when depth > 8 do
    {:error, "props", "CIR prop value exceeds maximum nesting depth of 8", "Flatten prop objects"}
  end

  defp check_props_recursive(%{"$expr" => ref} = map, ec, _depth) when map_size(map) == 1 do
    if valid_expr_ref?(ref, ec),
      do: :ok,
      else: {:error, "props", "CIR prop $expr reference out of bounds", "Fix $expr ref"}
  end

  defp check_props_recursive(%{"$expr" => _}, _ec, _depth) do
    {:error, "props", "CIR prop $expr object must not contain extra keys",
     "Use {\"$expr\": index} only"}
  end

  defp check_props_recursive(map, ec, depth) when is_map(map) do
    Enum.reduce_while(map, :ok, fn {k, v}, :ok ->
      cond do
        is_binary(k) and MapSet.member?(@forbidden_keys, k) ->
          {:halt,
           {:error, "props", "CIR prop contains forbidden prototype key `#{k}`",
            "Remove __proto__/constructor/prototype"}}

        true ->
          case check_props_recursive(v, ec, depth + 1) do
            :ok -> {:cont, :ok}
            err -> {:halt, err}
          end
      end
    end)
  end

  defp check_props_recursive(list, ec, depth) when is_list(list) do
    Enum.reduce_while(list, :ok, fn v, :ok ->
      case check_props_recursive(v, ec, depth + 1) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp check_props_recursive(_scalar, _ec, _depth), do: :ok

  defp check_bind_prop(%{"bind" => bind}, state) do
    cond do
      not is_binary(bind) or MapSet.member?(@forbidden_keys, bind) or
          not Regex.match?(@state_key_re, bind) ->
        {:error, "props", "CIR `bind` prop must be a valid state key string", "Fix bind key"}

      not Map.has_key?(state, bind) ->
        {:error, "props", "CIR `bind` prop references undeclared state key `#{bind}`",
         "Declare state slot via useState"}

      true ->
        :ok
    end
  end

  defp check_bind_prop(_props, _state), do: :ok

  defp check_special_component_props("Svg", props) do
    vb_ok? = is_nil(props["viewBox"]) or valid_view_box?(props["viewBox"])
    shapes = props["shapes"] || []

    cond do
      not vb_ok? ->
        {:error, "svg", "Invalid Svg viewBox", "Provide four numbers \"minX minY width height\""}

      not is_list(shapes) ->
        {:error, "svg", "Svg shapes must be a list", "Fix Svg shapes"}

      true ->
        case validate_svg_shapes_list(shapes, 0, 0) do
          {:ok, _count} ->
            :ok

          :error ->
            {:error, "svg", "Svg contains unsafe shape, paint, or exceeds 64 shapes",
             "Use safe SVG shapes"}
        end
    end
  end

  defp check_special_component_props("LinkCard", props) do
    cond do
      Map.has_key?(props, "href") and
          (not is_binary(props["href"]) or not safe_https_url?(props["href"])) ->
        {:error, "props", "LinkCard href must be a static safe https:// URL",
         "Use an https:// URL"}

      Map.has_key?(props, "favicon") and
          (not is_binary(props["favicon"]) or not safe_https_url?(props["favicon"])) ->
        {:error, "props", "LinkCard favicon must be a static safe https:// URL",
         "Use an https:// URL"}

      Map.has_key?(props, "ogImage") and
          (not is_binary(props["ogImage"]) or not safe_https_url?(props["ogImage"])) ->
        {:error, "props", "LinkCard ogImage must be a static safe https:// URL",
         "Use an https:// URL"}

      true ->
        :ok
    end
  end

  defp check_special_component_props("Surface", props) do
    with :ok <- validate_icon_prop(props["icon"], "Surface.icon"),
         :ok <- validate_people_prop(props["people"], "Surface.people") do
      :ok
    end
  end

  defp check_special_component_props("Item", props) do
    with :ok <- validate_icon_prop(props["icon"], "Item.icon"),
         :ok <- validate_people_prop(props["people"], "Item.people") do
      :ok
    end
  end

  defp check_special_component_props("Media", props) do
    if Map.has_key?(props, "src") and
         (not is_binary(props["src"]) or not safe_media_src?(props["src"])) do
      {:error, "props", "Media src must be a static safe https://, cas:, or same-origin path",
       "Fix Media src"}
    else
      :ok
    end
  end

  defp check_special_component_props("Grid", props) do
    case props["cols"] do
      nil -> :ok
      c when is_integer(c) and c >= 1 and c <= 8 -> :ok
      _ -> {:error, "props", "Grid cols must be an integer 1..8", "Set cols between 1 and 8"}
    end
  end

  defp check_special_component_props(_type, _props), do: :ok

  defp validate_icon_prop(nil, _field), do: :ok
  defp validate_icon_prop(%{"$expr" => _} = m, _field) when map_size(m) == 1, do: :ok

  defp validate_icon_prop(icon, field) when is_binary(icon) do
    cond do
      MapSet.member?(@allowed_icons, icon) ->
        :ok

      safe_media_src?(icon) ->
        :ok

      Regex.match?(@plain_icon_name_re, icon) ->
        # Allow plain identifier strings on stored legacy CIRs during revalidation;
        # new JSX compilation normalizes aliases and silently strips unknown icons.
        :ok

      true ->
        {:error, "props", "#{field} `#{icon}` is not a valid icon name or safe media src",
         "Use a supported icon name or a safe signed /v1/comma/cas/ui/... or public https:// URL"}
    end
  end

  defp validate_icon_prop(_icon, field) do
    {:error, "props", "#{field} must be a supported icon string or safe media src",
     "Use a supported icon name"}
  end

  defp validate_people_prop(nil, _field), do: :ok
  defp validate_people_prop(%{"$expr" => _} = m, _field) when map_size(m) == 1, do: :ok

  defp validate_people_prop(people, field)
       when is_list(people) and length(people) <= @max_people do
    Enum.reduce_while(people, :ok, fn entry, :ok ->
      case validate_person_entry(entry, field) do
        :ok -> {:cont, :ok}
        err -> {:halt, err}
      end
    end)
  end

  defp validate_people_prop(_people, field) do
    {:error, "props",
     "#{field} must be an array of at most #{@max_people} strings or {name, src?} objects",
     "Pass people as string names or {name, src?} objects"}
  end

  defp validate_person_entry(%{"$expr" => _} = m, _field) when map_size(m) == 1, do: :ok

  defp validate_person_entry(name, field) when is_binary(name) do
    trimmed = String.trim(name)

    if trimmed != "" and String.length(trimmed) <= @max_person_name_chars do
      :ok
    else
      {:error, "props", "#{field} string entry must be 1..#{@max_person_name_chars} characters",
       "Provide a non-empty person name"}
    end
  end

  defp validate_person_entry(%{} = entry, field) do
    keys = Map.keys(entry)
    extra_keys = Enum.reject(keys, &(&1 in ["name", "src"]))

    name_ok? =
      case Map.fetch(entry, "name") do
        {:ok, name} when is_binary(name) ->
          trimmed = String.trim(name)
          trimmed != "" and String.length(trimmed) <= @max_person_name_chars

        {:ok, %{"$expr" => _} = expr_map} when map_size(expr_map) == 1 ->
          true

        _ ->
          false
      end

    src_ok? =
      case Map.fetch(entry, "src") do
        :error -> true
        {:ok, src} when is_binary(src) -> safe_media_src?(src)
        {:ok, _non_static_or_invalid} -> false
      end

    cond do
      extra_keys != [] ->
        {:error, "props",
         "#{field} object entry only permits `name` and optional `src` (disallowed: #{Enum.join(extra_keys, ", ")})",
         "Remove extra keys from people entry"}

      not name_ok? ->
        {:error, "props", "#{field} object entry requires a non-empty `name`",
         "Provide a valid person name"}

      not src_ok? ->
        {:error, "props",
         "#{field} `src` must be a static safe /v1/comma/cas/ui/..., /cas/..., /blobs/..., /media/..., cas:, or validated public https:// URL",
         "Use a static signed CAS path or validated public https:// avatar URL"}

      true ->
        :ok
    end
  end

  defp validate_person_entry(_entry, field) do
    {:error, "props", "#{field} entries must be strings or {name, src?} objects",
     "Pass people as string names or {name, src?} objects"}
  end

  # ============================================================================
  # Security Validators (URL, Media, SVG Paint & Shape)
  # ============================================================================

  @doc false
  def safe_https_url?(url) when is_binary(url) do
    trimmed = String.trim(url)

    if trimmed != url or byte_size(url) == 0 or byte_size(url) > 2048 or
         has_control_or_ws?(url) do
      false
    else
      case URI.parse(url) do
        %URI{scheme: "https", host: host, userinfo: nil}
        when is_binary(host) and byte_size(host) > 0 ->
          not String.contains?(host, ["\\", "@"])

        _ ->
          false
      end
    end
  end

  def safe_https_url?(_), do: false

  defp has_control_or_ws?(bin) do
    bin
    |> :binary.bin_to_list()
    |> Enum.any?(fn b -> b <= 0x20 or b == 0x7F end)
  end

  defp safe_media_src?(src)
       when is_binary(src) and byte_size(src) > 0 and byte_size(src) <= 2048 do
    if has_control_or_ws?(src) or String.contains?(src, "\\") do
      false
    else
      cond do
        String.starts_with?(src, "https://") ->
          safe_public_https_url?(src)

        String.contains?(src, ["..", "%"]) ->
          false

        Regex.match?(@safe_media_path_re, src) ->
          true

        Regex.match?(@safe_cas_re, src) ->
          true

        true ->
          false
      end
    end
  end

  defp safe_media_src?(_), do: false

  @numeric_ip_like_re ~r/\A(?:0[xX][0-9a-fA-F]+|0[0-7]+|\d+)(?:\.(?:0[xX][0-9a-fA-F]+|0[0-7]+|\d+))*\z/

  defp safe_public_https_url?(url) do
    if safe_https_url?(url) and not String.contains?(url, "\\") do
      %URI{host: host} = URI.parse(url)
      trimmed_host = host |> String.trim() |> String.trim_trailing(".") |> String.downcase()

      cond do
        trimmed_host == "" ->
          false

        String.contains?(trimmed_host, "%") or not ascii_host?(trimmed_host) ->
          false

        PublicHostPolicy.blocked_name?(trimmed_host) ->
          false

        true ->
          case PublicHostPolicy.parse_ip_literal(trimmed_host) do
            {:ok, ip} ->
              not PublicHostPolicy.blocked_address?(ip)

            :error ->
              String.contains?(trimmed_host, ".") and
                not Regex.match?(@numeric_ip_like_re, trimmed_host)
          end
      end
    else
      false
    end
  end

  defp ascii_host?(host) when is_binary(host) do
    host
    |> :binary.bin_to_list()
    |> Enum.all?(fn b -> b > 0x20 and b < 0x7F end)
  end

  defp valid_view_box?(vb) when is_binary(vb) do
    case Regex.run(@view_box_re, vb) do
      [_, _x, _y, w_s, h_s] ->
        {w, _} = Float.parse(w_s)
        {h, _} = Float.parse(h_s)
        w > 0 and h > 0

      _ ->
        false
    end
  end

  defp valid_view_box?(_), do: false

  defp safe_paint?(paint)
       when is_binary(paint) and byte_size(paint) > 0 and byte_size(paint) <= 32 do
    lower = String.downcase(paint)

    cond do
      String.contains?(lower, ["url(", "script", "expression"]) -> false
      MapSet.member?(@semantic_paints, paint) -> true
      Regex.match?(@hex_color_re, paint) -> true
      true -> false
    end
  end

  defp safe_paint?(_), do: false

  defp safe_svg_shape?(shape) do
    case validate_svg_shape(shape, 0, 0) do
      {:ok, _} -> true
      :error -> false
    end
  end

  defp validate_svg_shapes_list(shapes, count, depth) do
    Enum.reduce_while(shapes, {:ok, count}, fn sh, {:ok, c} ->
      case validate_svg_shape(sh, c, depth) do
        {:ok, next_c} -> {:cont, {:ok, next_c}}
        :error -> {:halt, :error}
      end
    end)
  end

  defp validate_svg_shape(_shape, _count, depth) when depth > @max_svg_depth, do: :error
  defp validate_svg_shape(_shape, count, _depth) when count >= @max_svg_shapes, do: :error

  defp validate_svg_shape(%{"type" => type} = s, count, depth) when is_binary(type) do
    if not MapSet.member?(@svg_shape_tags, type) or not valid_svg_style_fields?(s) do
      :error
    else
      next_count = count + 1

      case type do
        "G" ->
          transform_ok? =
            is_nil(s["transform"]) or
              (is_binary(s["transform"]) and Regex.match?(@svg_transform_re, s["transform"]))

          if transform_ok? and is_list(s["children"]) do
            validate_svg_shapes_list(s["children"], next_count, depth + 1)
          else
            :error
          end

        "Path" ->
          if is_binary(s["d"]) and Regex.match?(@svg_path_re, s["d"]),
            do: {:ok, next_count},
            else: :error

        "Circle" ->
          if is_number(s["cx"]) and is_number(s["cy"]) and is_number(s["r"]) and s["r"] >= 0,
            do: {:ok, next_count},
            else: :error

        "Rect" ->
          if is_number(s["x"]) and is_number(s["y"]) and is_number(s["width"]) and
               is_number(s["height"]) and s["width"] >= 0 and s["height"] >= 0 and
               (is_nil(s["rx"]) or is_number(s["rx"])) and
               (is_nil(s["ry"]) or is_number(s["ry"])),
             do: {:ok, next_count},
             else: :error

        "Line" ->
          if is_number(s["x1"]) and is_number(s["y1"]) and is_number(s["x2"]) and
               is_number(s["y2"]),
             do: {:ok, next_count},
             else: :error

        t when t in ["Polyline", "Polygon"] ->
          if is_binary(s["points"]) and Regex.match?(@svg_points_re, s["points"]),
            do: {:ok, next_count},
            else: :error

        "Text" ->
          if is_number(s["x"]) and is_number(s["y"]) and is_binary(s["text"]) and
               String.length(s["text"]) <= 200,
             do: {:ok, next_count},
             else: :error
      end
    end
  end

  defp validate_svg_shape(_, _, _), do: :error

  defp valid_svg_style_fields?(s) do
    paints_ok? =
      Enum.all?(["fill", "stroke", "darkFill", "darkStroke"], fn k ->
        is_nil(s[k]) or safe_paint?(s[k])
      end)

    paints_ok? and
      (is_nil(s["fillRule"]) or s["fillRule"] in ["nonzero", "evenodd"]) and
      (is_nil(s["strokeWidth"]) or
         (is_number(s["strokeWidth"]) and s["strokeWidth"] >= 0 and s["strokeWidth"] <= 64)) and
      (is_nil(s["strokeLinecap"]) or s["strokeLinecap"] in ["butt", "round", "square"]) and
      (is_nil(s["strokeLinejoin"]) or s["strokeLinejoin"] in ["miter", "round", "bevel"]) and
      (is_nil(s["strokeDasharray"]) or
         (is_binary(s["strokeDasharray"]) and
            Regex.match?(@svg_dasharray_re, s["strokeDasharray"]))) and
      (is_nil(s["opacity"]) or
         (is_number(s["opacity"]) and s["opacity"] >= 0 and s["opacity"] <= 1))
  end

  # ============================================================================
  # Zero-Copy Binary Lexing Primitives (P1-5: slice-based, no byte-by-byte cons)
  # ============================================================================

  defp skip_ws(bin) do
    len = scan_ws_len(bin, 0, byte_size(bin))
    if len == 0, do: bin, else: binary_part(bin, len, byte_size(bin) - len)
  end

  defp scan_ws_len(bin, pos, total) when pos < total do
    if :binary.at(bin, pos) in [?\s, ?\t, ?\n, ?\r] do
      scan_ws_len(bin, pos + 1, total)
    else
      pos
    end
  end

  defp scan_ws_len(_bin, pos, _total), do: pos

  defp skip_ws_and_comments(bin) do
    bin = skip_ws(bin)

    case bin do
      <<"//", rest::binary>> ->
        len = scan_to_newline(rest, 0, byte_size(rest))
        skip_ws_and_comments(binary_part(rest, len, byte_size(rest) - len))

      <<"/*", rest::binary>> ->
        case :binary.match(rest, "*/") do
          {pos, 2} ->
            skip_ws_and_comments(binary_part(rest, pos + 2, byte_size(rest) - pos - 2))

          :nomatch ->
            <<>>
        end

      _ ->
        bin
    end
  end

  defp scan_to_newline(bin, pos, total) when pos < total do
    if :binary.at(bin, pos) == ?\n, do: pos + 1, else: scan_to_newline(bin, pos + 1, total)
  end

  defp scan_to_newline(_bin, pos, _total), do: pos

  defp read_ident(<<ch, _::binary>> = bin)
       when ch in ?a..?z or ch in ?A..?Z or ch == ?_ or ch == ?$ do
    len = scan_ident_len(bin, 1, byte_size(bin))
    {:ok, binary_part(bin, 0, len), binary_part(bin, len, byte_size(bin) - len)}
  end

  defp read_ident(_), do: :error

  defp scan_ident_len(bin, pos, total) when pos < total do
    ch = :binary.at(bin, pos)

    if ch in ?a..?z or ch in ?A..?Z or ch in ?0..?9 or ch in [?_, ?$] do
      scan_ident_len(bin, pos + 1, total)
    else
      pos
    end
  end

  defp scan_ident_len(_bin, pos, _total), do: pos

  defp read_attr_name(<<ch, _::binary>> = bin)
       when ch in ?a..?z or ch in ?A..?Z or ch == ?_ or ch == ?$ do
    len = scan_attr_name_len(bin, 1, byte_size(bin))
    {:ok, binary_part(bin, 0, len), binary_part(bin, len, byte_size(bin) - len)}
  end

  defp read_attr_name(_), do: :error

  defp scan_attr_name_len(bin, pos, total) when pos < total do
    ch = :binary.at(bin, pos)

    if ch in ?a..?z or ch in ?A..?Z or ch in ?0..?9 or ch in [?_, ?$, ?-] do
      scan_attr_name_len(bin, pos + 1, total)
    else
      pos
    end
  end

  defp scan_attr_name_len(_bin, pos, _total), do: pos

  defp ident_cont_next?(<<ch, _::binary>>)
       when ch in ?a..?z or ch in ?A..?Z or ch in ?0..?9 or ch in [?_, ?$],
       do: true

  defp ident_cont_next?(_), do: false

  defp read_ident_or_stream(rest, streaming?) do
    case read_ident(rest) do
      {:ok, _, _} = ok -> ok
      :error -> fail_or_stream(streaming?, "code", "Expected identifier")
    end
  end

  defp expect_char_or_stream(<<ch, rest::binary>>, ch, _streaming?), do: {:ok, rest}
  defp expect_char_or_stream(_, _ch, true), do: :eof_streaming

  defp expect_char_or_stream(_, ch, false),
    do: fail!("code", "Expected `#{<<ch>>}`")

  defp fail_or_stream(true, _field, _msg), do: :eof_streaming
  defp fail_or_stream(false, field, msg), do: fail!(field, msg)

  # Slice-based string reader supporting \n, \t, \r, \", \', \\, \/, \uXXXX
  defp read_string_body(bin, quote_ch, streaming?) do
    read_string_loop(bin, quote_ch, <<>>, streaming?)
  end

  defp read_string_loop(<<>>, _q, _acc, true), do: :eof_streaming
  defp read_string_loop(<<>>, _q, _acc, false), do: fail!("code", "Unterminated string literal")

  defp read_string_loop(<<q, rest::binary>>, q, acc, _streaming?), do: {:ok, acc, rest}

  defp read_string_loop(<<"\\", rest::binary>>, q, acc, streaming?) do
    case decode_escape(rest, streaming?) do
      {:ok, ch_bin, after_esc} -> read_string_loop(after_esc, q, acc <> ch_bin, streaming?)
      :eof_streaming -> :eof_streaming
    end
  end

  defp read_string_loop(bin, q, acc, streaming?) do
    len = scan_plain_str_len(bin, q, 0, byte_size(bin))
    chunk = binary_part(bin, 0, len)
    rest = binary_part(bin, len, byte_size(bin) - len)
    read_string_loop(rest, q, acc <> chunk, streaming?)
  end

  defp scan_plain_str_len(bin, q, pos, total) when pos < total do
    ch = :binary.at(bin, pos)
    if ch == q or ch == ?\\, do: pos, else: scan_plain_str_len(bin, q, pos + 1, total)
  end

  defp scan_plain_str_len(_bin, _q, pos, _total), do: pos

  defp decode_escape(<<>>, true), do: :eof_streaming
  defp decode_escape(<<>>, false), do: fail!("code", "Unterminated escape sequence")
  defp decode_escape(<<"n", r::binary>>, _), do: {:ok, "\n", r}
  defp decode_escape(<<"r", r::binary>>, _), do: {:ok, "\r", r}
  defp decode_escape(<<"t", r::binary>>, _), do: {:ok, "\t", r}
  defp decode_escape(<<"\\", r::binary>>, _), do: {:ok, "\\", r}
  defp decode_escape(<<"\"", r::binary>>, _), do: {:ok, "\"", r}
  defp decode_escape(<<"'", r::binary>>, _), do: {:ok, "'", r}
  defp decode_escape(<<"`", r::binary>>, _), do: {:ok, "`", r}
  defp decode_escape(<<"$", r::binary>>, _), do: {:ok, "$", r}
  defp decode_escape(<<"/", r::binary>>, _), do: {:ok, "/", r}

  defp decode_escape(<<"u", h1, h2, h3, h4, r::binary>>, streaming?) do
    hex = <<h1, h2, h3, h4>>

    case Integer.parse(hex, 16) do
      {cp, ""} when (cp >= 0 and cp <= 0xD7FF) or (cp >= 0xE000 and cp <= 0xFFFF) ->
        {:ok, <<cp::utf8>>, r}

      _ ->
        if streaming?, do: :eof_streaming, else: fail!("code", "Invalid \\u#{hex} unicode escape")
    end
  end

  defp decode_escape(<<"u", _::binary>>, true), do: :eof_streaming

  defp decode_escape(<<"u", _::binary>>, false),
    do: fail!("code", "Incomplete \\uXXXX unicode escape")

  defp decode_escape(<<ch, r::binary>>, _), do: {:ok, <<ch>>, r}

  # Number reader supporting integers, floats, and scientific notation (1e-3, 2.5E+4)
  defp read_number(bin, streaming?) do
    total = byte_size(bin)
    pos = if total > 0 and :binary.at(bin, 0) == ?-, do: 1, else: 0
    pos_int = scan_digits(bin, pos, total)

    if pos_int == pos do
      fail_or_stream(streaming?, "code", "Invalid number literal")
    else
      {pos_frac, is_float?} =
        if pos_int < total and :binary.at(bin, pos_int) == ?. do
          p = scan_digits(bin, pos_int + 1, total)
          {p, true}
        else
          {pos_int, false}
        end

      {pos_end, is_float?} =
        if pos_frac < total and :binary.at(bin, pos_frac) in [?e, ?E] do
          p1 = pos_frac + 1
          p2 = if p1 < total and :binary.at(bin, p1) in [?+, ?-], do: p1 + 1, else: p1
          p3 = scan_digits(bin, p2, total)
          if p3 > p2, do: {p3, true}, else: {pos_frac, is_float?}
        else
          {pos_frac, is_float?}
        end

      num_str = binary_part(bin, 0, pos_end)
      rest = binary_part(bin, pos_end, total - pos_end)

      if is_float? do
        case Float.parse(num_str) do
          {f, ""} -> {:ok, f, rest}
          _ -> fail_or_stream(streaming?, "code", "Invalid float literal `#{num_str}`")
        end
      else
        {:ok, String.to_integer(num_str), rest}
      end
    end
  end

  defp scan_digits(bin, pos, total) when pos < total do
    if :binary.at(bin, pos) in ?0..?9, do: scan_digits(bin, pos + 1, total), else: pos
  end

  defp scan_digits(_bin, pos, _total), do: pos

  defp read_jsx_text(bin) do
    len = scan_jsx_text_len(bin, 0, byte_size(bin))
    {binary_part(bin, 0, len), binary_part(bin, len, byte_size(bin) - len)}
  end

  defp scan_jsx_text_len(bin, pos, total) when pos < total do
    if :binary.at(bin, pos) in [?<, ?{], do: pos, else: scan_jsx_text_len(bin, pos + 1, total)
  end

  defp scan_jsx_text_len(_bin, pos, _total), do: pos

  defp normalize_jsx_text(s) do
    if String.contains?(s, ["\n", "\r"]) do
      lines = String.split(s, ~r/\r\n|\n|\r/)
      last_idx = length(lines) - 1

      lines
      |> Enum.with_index()
      |> Enum.map(fn {line, idx} ->
        line = if idx > 0, do: String.trim_leading(line), else: line
        if idx < last_idx, do: String.trim_trailing(line), else: line
      end)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" ")
      |> then(&Regex.replace(~r/[ \t]+/, &1, " "))
    else
      Regex.replace(~r/[ \t]+/, s, " ")
    end
  end

  defp first_non_empty(list) do
    Enum.find_value(list, fn
      s when is_binary(s) ->
        t = String.trim(s)
        if t == "", do: nil, else: t

      _ ->
        nil
    end)
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
