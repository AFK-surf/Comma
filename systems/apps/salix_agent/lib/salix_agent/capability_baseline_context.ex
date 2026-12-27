defmodule SalixAgent.CapabilityBaselineContext do
  @moduledoc """
  Per-generation capability baseline context provider.

  Emits a compact, deterministic `capability_baseline` runtime message (as
  untrusted `model_context` data in `messages`, never in the static system
  prompt prefix) summarizing the current Workspace's active plugins, IM
  connects, and MCP servers intersected with the round's final `tool_disclosure`
  and policies, using honest readiness states:

  CMFT also renders this bounded baseline into `system_instructions` via
  `cmft_section/1`, so rendered output must remain strictly bounded and free of
  untrusted third-party text.

    * `ready` — discovery succeeded and at least one capability is enabled and callable;
    * `configured` — discovery succeeded and bindings exist, but none currently have callable tools;
    * `empty` — discovery succeeded and none are configured/enabled;
    * `unknown` — the provider seam was unavailable, partial, or errored (never
      misrepresented as disconnected or unauthorized);
    * `omitted` — the capability family is disallowed by round policy (e.g.
      `CrossSwarmAskPolicy`); omitted from rendered output and discovery hints.

  Discovery tool hints (`im.connects_list`, `mcp.list`) are derived
  independently from explicit callability in `tool_disclosure`, so policies
  such as `PrivacyCftPolicy` (which allow specific chat reads while hiding
  `im.connects_list`) never prompt the model to call a disallowed tool.

  Each visible section has its own bounded byte budget so long plugin lists
  never crowd out IM connects or MCP servers within the 2048-byte cap.
  """

  require SalixAgent.InternalSession

  alias SalixAgent.InternalSession

  @provider "capability_baseline"
  @max_plugins 40
  @max_im_providers 20
  @max_mcp_bindings 25
  @max_alias_bytes 64
  @max_plugins_section_bytes 640
  @max_im_section_bytes 420
  @max_mcp_section_bytes 640
  @max_content_bytes 2048

  @doc "The provider state key."
  def provider, do: @provider

  @doc """
  Builds a normalized capability signals map from already-computed round reads
  and final `tool_disclosure` (zero extra network or DB calls).
  """
  def build_signals(opts) when is_list(opts), do: opts |> Map.new() |> build_signals()

  def build_signals(opts) when is_map(opts) do
    callable_tools = extract_callable_tools(value(opts, :tool_disclosure))

    %{
      "plugins" => normalize_plugins(opts),
      "im_connects" => normalize_im_connects(opts, callable_tools),
      "mcp" => normalize_mcp(opts, callable_tools)
    }
  end

  @doc "Whether `session_config` carries a capability baseline that covers MCP."
  def covers_mcp?(session_config) when is_map(session_config) do
    case value(session_config, :capability_baseline) do
      %{} = raw_signals ->
        signals = normalize_signals(raw_signals)
        get_in(signals, ["mcp", "status"]) != "omitted"

      _ ->
        false
    end
  end

  def covers_mcp?(_session_config), do: false

  @doc "Whether `tool_disclosure` permits MCP discovery or any callable `mcp.*` tool."
  def mcp_allowed_in_disclosure?(%{} = disclosure) do
    case extract_callable_tools(disclosure) do
      nil -> true
      callable_tools -> mcp_allowed?(callable_tools)
    end
  end

  def mcp_allowed_in_disclosure?(_disclosure), do: true

  @doc "Whether `tool_disclosure` exposes `mcp.list` as explicitly callable."
  def mcp_discovery_callable_in_disclosure?(%{} = disclosure) do
    case extract_callable_tools(disclosure) do
      nil -> true
      callable_tools -> MapSet.member?(callable_tools, "mcp.list")
    end
  end

  def mcp_discovery_callable_in_disclosure?(_disclosure), do: true

  @doc "Whether `tool_disclosure` permits external IM discovery or any callable external `im_api.*` tool."
  def im_allowed_in_disclosure?(%{} = disclosure) do
    case extract_callable_tools(disclosure) do
      nil -> true
      callable_tools -> im_allowed?(callable_tools)
    end
  end

  def im_allowed_in_disclosure?(_disclosure), do: true

  @doc """
  `{messages, state}` for the activation about to run. `known` is the provider
  state map the Session adopted last time. Returns `{[], %{}}` when
  `session_config` does not supply capability baseline signals.
  """
  def prepare(session, session_config, known) when is_map(session_config) and is_map(known) do
    case value(session_config, :capability_baseline) do
      %{} = raw_signals ->
        signals = normalize_signals(raw_signals)
        previous = known[@provider] || %{}

        state =
          %{
            "fingerprint" => fingerprint(signals),
            "summary_sequence" => summary_sequence(session)
          }
          |> put_present("compacted_through", compacted_through(session))

        if previous == state do
          {[], state}
        else
          {[payload(signals)], state}
        end

      _other ->
        {[], %{}}
    end
  end

  def prepare(_session, _session_config, _known), do: {[], %{}}

  @doc """
  Renders the capability baseline section for CMFT `system_instructions`,
  or `nil` when `session_config` does not supply capability baseline signals.
  """
  def cmft_section(session_config) when is_map(session_config) do
    case value(session_config, :capability_baseline) do
      %{} = raw_signals ->
        case raw_signals |> normalize_signals() |> render_content() do
          content when is_binary(content) and content != "" ->
            "## Capability Baseline\n\n" <> content

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  def cmft_section(_session_config), do: nil

  @doc false
  def render_content(signals) when is_map(signals) do
    plugins = signals["plugins"] || %{"status" => "unknown", "enabled_ids" => []}
    im = signals["im_connects"] || %{"status" => "unknown", "providers" => []}
    mcp = signals["mcp"] || %{"status" => "unknown", "bindings" => []}

    im_omitted? = im["status"] == "omitted"
    mcp_omitted? = mcp["status"] == "omitted"

    im_discovery_callable? = not im_omitted? and Map.get(im, "discovery_callable", true) == true

    mcp_discovery_callable? =
      not mcp_omitted? and Map.get(mcp, "discovery_callable", true) == true

    lines =
      [
        "Current capability baseline for this generation (replaces any earlier capability baseline in your context).",
        "- plugins: #{format_plugins(plugins)}",
        unless(im_omitted?,
          do: "- im_connects: #{format_im_connects(im, im_discovery_callable?)}"
        ),
        unless(mcp_omitted?, do: "- mcp_servers: #{format_mcp(mcp, mcp_discovery_callable?)}"),
        render_footer(im_discovery_callable?, mcp_discovery_callable?)
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join("\n")

    truncate_utf8_bytes(lines, @max_content_bytes, "\n... (truncated)")
  end

  defp render_footer(false, false) do
    "Verify tools against this baseline before acting; do not treat `unknown` as disconnected or unauthorized."
  end

  defp render_footer(im_discovery_callable?, mcp_discovery_callable?) do
    tools =
      [
        if(im_discovery_callable?, do: "im.connects_list"),
        if(mcp_discovery_callable?, do: "mcp.list")
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    "Verify channels and tools against this baseline and discovery tools (#{tools}) before acting; do not treat `unknown` as disconnected or unauthorized."
  end

  # ---- signal normalization ----

  defp normalize_signals(%{"plugins" => _, "im_connects" => _, "mcp" => _} = signals) do
    %{
      "plugins" => normalize_plugin_section(signals["plugins"]),
      "im_connects" => normalize_im_section(signals["im_connects"]),
      "mcp" => normalize_mcp_section(signals["mcp"])
    }
  end

  defp normalize_signals(raw) when is_map(raw), do: build_signals(raw)

  defp normalize_plugins(opts) do
    status = value(opts, :plugin_status)
    projection = value(opts, :plugin_projection)

    cond do
      status in [:unavailable, :error, "unknown"] or not is_map(projection) ->
        %{"status" => "unknown", "enabled_ids" => []}

      true ->
        ids =
          projection
          |> value(:enabled_plugin_ids)
          |> normalize_string_list()

        %{
          "status" => if(ids == [], do: "empty", else: "ready"),
          "enabled_ids" => ids
        }
    end
  end

  defp normalize_plugin_section(section) when is_map(section) do
    status = normalize_status(value(section, :status))
    ids = section |> value(:enabled_ids) |> normalize_string_list()

    status =
      if status == "unknown" do
        "unknown"
      else
        if ids == [], do: "empty", else: "ready"
      end

    %{"status" => status, "enabled_ids" => if(status == "unknown", do: [], else: ids)}
  end

  defp normalize_plugin_section(_), do: %{"status" => "unknown", "enabled_ids" => []}

  defp normalize_im_connects(opts, callable_tools) do
    status = value(opts, :im_status)

    im_discovery_callable? =
      callable_tools == nil or MapSet.member?(callable_tools, "im.connects_list")

    cond do
      callable_tools != nil and not im_allowed?(callable_tools) ->
        %{
          "status" => "omitted",
          "providers" => [],
          "all_providers" => [],
          "unknown_providers" => [],
          "discovery_callable" => false
        }

      status in [:unavailable, :error, "unknown"] ->
        %{
          "status" => "unknown",
          "providers" => [],
          "all_providers" => [],
          "unknown_providers" => [],
          "discovery_callable" => im_discovery_callable?
        }

      true ->
        all_providers =
          case value(opts, :im_providers) do
            providers when is_list(providers) ->
              normalize_string_list(providers)

            _ ->
              opts
              |> value(:im_entries)
              |> extract_im_providers_from_entries()
          end

        all_providers =
          if callable_tools != nil do
            Enum.filter(all_providers, fn provider ->
              provider == "internal" or
                Enum.any?(callable_tools, &String.starts_with?(&1, "im_api." <> provider <> "."))
            end)
          else
            all_providers
          end

        unknown_providers =
          opts
          |> value(:im_unknown_providers)
          |> normalize_string_list()
          |> Enum.reject(&(&1 == "internal"))

        external = Enum.reject(all_providers, &(&1 == "internal"))

        im_section_status =
          cond do
            external != [] -> "ready"
            unknown_providers != [] -> "unknown"
            true -> "empty"
          end

        %{
          "status" => im_section_status,
          "providers" => external,
          "all_providers" => all_providers,
          "unknown_providers" => unknown_providers,
          "discovery_callable" => im_discovery_callable?
        }
    end
  end

  defp normalize_im_section(section) when is_map(section) do
    status = normalize_status(value(section, :status))
    discovery_callable = value(section, :discovery_callable) != false

    case status do
      "omitted" ->
        %{
          "status" => "omitted",
          "providers" => [],
          "all_providers" => [],
          "unknown_providers" => [],
          "discovery_callable" => false
        }

      "unknown" ->
        unknown_providers = section |> value(:unknown_providers) |> normalize_string_list()

        %{
          "status" => "unknown",
          "providers" => [],
          "all_providers" => [],
          "unknown_providers" => unknown_providers,
          "discovery_callable" => discovery_callable
        }

      _ ->
        providers = section |> value(:providers) |> normalize_string_list()
        all_providers = section |> value(:all_providers) |> normalize_string_list()

        all_providers =
          if all_providers == [] and providers != [], do: providers, else: all_providers

        external = Enum.reject(providers, &(&1 == "internal"))

        unknown_providers =
          section
          |> value(:unknown_providers)
          |> normalize_string_list()
          |> Enum.reject(&(&1 == "internal"))

        section_status =
          cond do
            external != [] -> "ready"
            unknown_providers != [] -> "unknown"
            true -> "empty"
          end

        %{
          "status" => section_status,
          "providers" => external,
          "all_providers" => all_providers,
          "unknown_providers" => unknown_providers,
          "discovery_callable" => discovery_callable
        }
    end
  end

  defp normalize_im_section(_),
    do: %{
      "status" => "unknown",
      "providers" => [],
      "all_providers" => [],
      "unknown_providers" => [],
      "discovery_callable" => true
    }

  defp normalize_mcp(opts, callable_tools) do
    status = value(opts, :mcp_status)
    provider_state = value(opts, :mcp_provider_state)
    revision = if is_map(provider_state), do: optional_string(value(provider_state, :revision))
    mcp_discovery_callable? = callable_tools == nil or MapSet.member?(callable_tools, "mcp.list")

    cond do
      callable_tools != nil and not mcp_allowed?(callable_tools) ->
        %{"status" => "omitted", "bindings" => [], "discovery_callable" => false}

      status in [:unavailable, :error, "unknown"] ->
        %{
          "status" => "unknown",
          "bindings" => [],
          "discovery_callable" => mcp_discovery_callable?
        }
        |> put_present("revision", revision)

      true ->
        tool_counts =
          if callable_tools != nil do
            count_mcp_tools_from_names(callable_tools)
          else
            count_mcp_tools(value(opts, :mcp_entries))
          end

        bindings =
          provider_state
          |> extract_mcp_bindings(tool_counts)
          |> Enum.sort_by(& &1["name"])

        %{
          "status" => mcp_bindings_status(bindings),
          "bindings" => bindings,
          "discovery_callable" => mcp_discovery_callable?
        }
        |> put_present("revision", revision)
    end
  end

  defp normalize_mcp_section(section) when is_map(section) do
    status = normalize_status(value(section, :status))
    revision = optional_string(value(section, :revision))
    discovery_callable = value(section, :discovery_callable) != false

    case status do
      "omitted" ->
        %{"status" => "omitted", "bindings" => [], "discovery_callable" => false}

      "unknown" ->
        %{"status" => "unknown", "bindings" => [], "discovery_callable" => discovery_callable}
        |> put_present("revision", revision)

      _ ->
        bindings =
          section
          |> value(:bindings)
          |> List.wrap()
          |> Enum.filter(&is_map/1)
          |> Enum.map(fn binding ->
            %{
              "name" => to_string(value(binding, :name) || value(binding, :alias) || ""),
              "enabled" => value(binding, :enabled) != false,
              "connection_status" => optional_string(value(binding, :connection_status)),
              "tool_count" => non_neg_int(value(binding, :tool_count))
            }
          end)
          |> Enum.reject(&(&1["name"] == ""))
          |> Enum.sort_by(& &1["name"])

        %{
          "status" => mcp_bindings_status(bindings),
          "bindings" => bindings,
          "discovery_callable" => discovery_callable
        }
        |> put_present("revision", revision)
    end
  end

  defp normalize_mcp_section(_),
    do: %{"status" => "unknown", "bindings" => [], "discovery_callable" => true}

  defp mcp_bindings_status([]), do: "empty"

  defp mcp_bindings_status(bindings) do
    if Enum.any?(bindings, &binding_ready?/1), do: "ready", else: "configured"
  end

  @doc false
  def binding_ready?(binding) when is_map(binding) do
    binding["enabled"] != false and non_neg_int(binding["tool_count"]) > 0
  end

  def binding_ready?(_binding), do: false

  defp extract_callable_tools(%{} = disclosure) do
    case value(disclosure, :tools) do
      tools when is_list(tools) ->
        tools
        |> Enum.filter(fn
          %{} = tool -> Map.get(tool, "callable", Map.get(tool, :callable, false)) == true
          _ -> false
        end)
        |> Enum.map(&to_string(value(&1, :name) || ""))
        |> Enum.reject(&(&1 == ""))
        |> MapSet.new()

      _ ->
        nil
    end
  end

  defp extract_callable_tools(_disclosure), do: nil

  defp mcp_allowed?(callable_tools) do
    MapSet.member?(callable_tools, "mcp.list") or
      Enum.any?(callable_tools, &String.starts_with?(&1, "mcp."))
  end

  defp im_allowed?(callable_tools) do
    MapSet.member?(callable_tools, "im.connects_list") or
      Enum.any?(callable_tools, fn name ->
        String.starts_with?(name, "im_api.") and not String.starts_with?(name, "im_api.internal.")
      end)
  end

  defp extract_mcp_bindings(provider_state, tool_counts) when is_map(provider_state) do
    raw_bindings =
      provider_state
      |> value(:bindings)
      |> List.wrap()
      |> Enum.filter(&is_map/1)

    from_state =
      Enum.map(raw_bindings, fn binding ->
        name =
          to_string(
            value(binding, :alias) || value(binding, :name) || value(binding, :binding_id) || ""
          )
          |> String.trim()

        enabled = value(binding, :enabled) != false

        %{
          "name" => name,
          "enabled" => enabled,
          "connection_status" => optional_string(value(binding, :status)),
          "tool_count" => if(enabled, do: Map.get(tool_counts, name, 0), else: 0)
        }
      end)
      |> Enum.reject(&(&1["name"] == ""))

    known_names = MapSet.new(from_state, & &1["name"])

    from_entries =
      tool_counts
      |> Enum.reject(fn {name, _count} -> MapSet.member?(known_names, name) end)
      |> Enum.map(fn {name, count} ->
        %{
          "name" => name,
          "enabled" => true,
          "connection_status" => nil,
          "tool_count" => count
        }
      end)

    from_state ++ from_entries
  end

  defp extract_mcp_bindings(_provider_state, tool_counts) do
    Enum.map(tool_counts, fn {name, count} ->
      %{
        "name" => name,
        "enabled" => true,
        "connection_status" => nil,
        "tool_count" => count
      }
    end)
  end

  defp count_mcp_tools(entries) when is_list(entries) do
    entries
    |> Enum.filter(fn
      %{} = entry -> Map.get(entry, "callable", Map.get(entry, :callable, false)) == true
      _ -> false
    end)
    |> Enum.map(&to_string(value(&1, :name) || ""))
    |> count_mcp_tools_from_names()
  end

  defp count_mcp_tools(_entries), do: %{}

  defp count_mcp_tools_from_names(names) do
    Enum.reduce(names, %{}, fn name, acc ->
      case String.split(name, ".", parts: 3) do
        ["mcp", binding_alias, _tool_alias] when binding_alias != "" ->
          Map.update(acc, binding_alias, 1, &(&1 + 1))

        _ ->
          acc
      end
    end)
  end

  defp extract_im_providers_from_entries(entries) when is_list(entries) do
    entries
    |> Enum.flat_map(fn entry ->
      name = if is_map(entry), do: to_string(value(entry, :name) || ""), else: ""

      case String.split(name, ".", parts: 3) do
        ["im_api", provider, _op] when provider != "" -> [provider]
        _ -> []
      end
    end)
    |> normalize_string_list()
  end

  defp extract_im_providers_from_entries(_entries), do: []

  # ---- rendering with per-section budgets ----

  defp format_plugins(%{"status" => "unknown"}),
    do: "unknown (discovery status unknown)"

  defp format_plugins(%{"status" => "empty"}),
    do: "empty (none enabled)"

  defp format_plugins(%{"status" => "ready", "enabled_ids" => ids}) do
    items = Enum.map(ids, &truncate_alias/1)
    "ready (#{bounded_join(items, @max_plugins, @max_plugins_section_bytes)})"
  end

  defp format_im_connects(
         %{"status" => "unknown", "unknown_providers" => [_ | _] = unknown},
         true
       ) do
    items = Enum.map(unknown, &truncate_alias/1)

    "unknown (#{bounded_join(items, @max_im_providers, @max_im_section_bytes)}: discovery status unknown; inspect with im.connects_list before concluding)"
  end

  defp format_im_connects(
         %{"status" => "unknown", "unknown_providers" => [_ | _] = unknown},
         false
       ) do
    items = Enum.map(unknown, &truncate_alias/1)

    "unknown (#{bounded_join(items, @max_im_providers, @max_im_section_bytes)}: discovery status unknown)"
  end

  defp format_im_connects(%{"status" => "unknown"}, true),
    do: "unknown (discovery status unknown; inspect with im.connects_list before concluding)"

  defp format_im_connects(%{"status" => "unknown"}, false),
    do: "unknown (discovery status unknown)"

  defp format_im_connects(%{"status" => "empty"}, _discovery_callable?),
    do: "empty (none configured)"

  defp format_im_connects(
         %{"status" => "ready", "providers" => providers} = section,
         _discovery_callable?
       ) do
    items = Enum.map(providers, &truncate_alias/1)
    ready_text = bounded_join(items, @max_im_providers, @max_im_section_bytes)

    {partial_unknown, missing_unknown} =
      section
      |> Map.get("unknown_providers", [])
      |> Enum.split_with(&(&1 in providers))

    notes =
      []
      |> maybe_append_im_unknown_note(
        "delegated/partial unknown",
        Enum.map(partial_unknown, &truncate_alias/1)
      )
      |> maybe_append_im_unknown_note(
        "unknown",
        Enum.map(missing_unknown, &truncate_alias/1)
      )

    case notes do
      [] -> "ready (#{ready_text})"
      _ -> "ready (#{ready_text}; #{Enum.join(notes, "; ")})"
    end
  end

  defp maybe_append_im_unknown_note(notes, _label, []), do: notes

  defp maybe_append_im_unknown_note(notes, label, items),
    do: notes ++ ["#{label}: #{bounded_join(items, @max_im_providers, 160)}"]

  defp format_mcp(%{"status" => "unknown"}, true),
    do: "unknown (discovery status unknown; inspect with mcp.list before concluding)"

  defp format_mcp(%{"status" => "unknown"}, false),
    do: "unknown (discovery status unknown)"

  defp format_mcp(%{"status" => "empty"}, _discovery_callable?),
    do: "empty (none bound)"

  defp format_mcp(%{"status" => "configured", "bindings" => bindings}, _discovery_callable?) do
    formatted = Enum.map(bindings, &format_mcp_binding/1)
    "configured (0 ready: #{bounded_join(formatted, @max_mcp_bindings, @max_mcp_section_bytes)})"
  end

  defp format_mcp(%{"status" => "ready", "bindings" => bindings}, _discovery_callable?) do
    formatted = Enum.map(bindings, &format_mcp_binding/1)
    "ready (#{bounded_join(formatted, @max_mcp_bindings, @max_mcp_section_bytes)})"
  end

  defp format_mcp_binding(binding) do
    enabled = if binding["enabled"] == false, do: "disabled", else: "enabled"
    tools = "#{binding["tool_count"] || 0} tools"

    details =
      case binding["connection_status"] do
        status when is_binary(status) and status != "" -> "#{enabled}, #{status}, #{tools}"
        _ -> "#{enabled}, #{tools}"
      end

    "#{truncate_alias(binding["name"])} [#{details}]"
  end

  defp truncate_alias(text), do: truncate_utf8_bytes(to_string(text || ""), @max_alias_bytes, "…")

  defp bounded_join(items, max_items, max_bytes) do
    total = length(items)
    capped = Enum.take(items, max_items)

    {kept, _bytes} =
      Enum.reduce_while(capped, {[], 0}, fn item, {acc, bytes} ->
        sep = if acc == [], do: 0, else: 2
        next_bytes = bytes + sep + byte_size(item)

        if next_bytes <= max_bytes or acc == [] do
          {:cont, {[item | acc], next_bytes}}
        else
          {:halt, {acc, bytes}}
        end
      end)

    kept = Enum.reverse(kept)
    omitted = total - length(kept)
    text = Enum.join(kept, ", ")
    if omitted > 0, do: "#{text}, ... (+#{omitted} more)", else: text
  end

  @doc false
  def truncate_utf8_bytes(text, max_bytes, suffix \\ "…")
      when is_binary(text) and is_integer(max_bytes) and max_bytes > 0 do
    if byte_size(text) <= max_bytes do
      text
    else
      budget = max(max_bytes - byte_size(suffix), 0)
      prefix = take_utf8_bytes(text, budget, <<>>)
      prefix <> suffix
    end
  end

  defp take_utf8_bytes(<<char::utf8, rest::binary>>, budget, acc) do
    encoded = <<char::utf8>>
    size = byte_size(encoded)

    if size <= budget do
      take_utf8_bytes(rest, budget - size, <<acc::binary, encoded::binary>>)
    else
      acc
    end
  end

  defp take_utf8_bytes(_rest, _budget, acc), do: acc

  # ---- payload & state helpers ----

  defp payload(signals) do
    %{
      "runtime_message_id" => "capability-baseline:" <> SystemsRuntime.Proc.uuid(),
      "runtime_message_type" => "capability_baseline",
      "content_kind" => "model_context",
      "summary" => "current capability baseline",
      "content" => render_content(signals),
      "created_at" => SystemsClock.system_time(:second),
      "source_refs" => %{"providers" => [@provider]}
    }
  end

  defp fingerprint(signals) do
    canonical = [
      signals["plugins"]["status"],
      signals["plugins"]["enabled_ids"],
      signals["im_connects"]["status"],
      signals["im_connects"]["providers"],
      signals["im_connects"]["unknown_providers"],
      signals["im_connects"]["discovery_callable"],
      signals["mcp"]["status"],
      signals["mcp"]["revision"],
      signals["mcp"]["discovery_callable"],
      Enum.map(signals["mcp"]["bindings"], fn b ->
        [b["name"], b["enabled"], b["connection_status"], b["tool_count"]]
      end)
    ]

    :crypto.hash(:sha256, Jason.encode!(canonical))
    |> Base.url_encode64(padding: false)
    |> binary_part(0, 16)
  end

  defp summary_sequence(session) when InternalSession.is_session(session),
    do: InternalSession.get(session, :summary_sequence) || 0

  defp summary_sequence(session) when is_map(session),
    do: value(session, :summary_sequence) || 0

  defp summary_sequence(_session), do: 0

  defp compacted_through(session) when InternalSession.is_session(session),
    do: InternalSession.compacted_through(session)

  defp compacted_through(session) when is_map(session), do: value(session, :compacted_through)
  defp compacted_through(_session), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp normalize_status(status) when status in ["ready", :ready], do: "ready"
  defp normalize_status(status) when status in ["configured", :configured], do: "configured"
  defp normalize_status(status) when status in ["empty", :empty], do: "empty"
  defp normalize_status(status) when status in ["omitted", :omitted], do: "omitted"
  defp normalize_status(_status), do: "unknown"

  defp normalize_string_list(list) when is_list(list) do
    list
    |> Enum.map(&(&1 |> to_string() |> String.trim()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_string_list(_), do: []

  defp optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp optional_string(_), do: nil

  defp non_neg_int(value) when is_integer(value) and value >= 0, do: value
  defp non_neg_int(_), do: 0

  defp value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, to_string(key)))
  defp value(_map, _key), do: nil
end
