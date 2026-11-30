defmodule SalixAgent.Loops.WebhookCompactor do
  @moduledoc """
  Deterministic compactor for inbound Loop webhook and Composio trigger payloads.

  Spinfoam guests enforce a 16 KiB / 4096-node / depth-32 ceiling on the full
  event JSON envelope (`{"event_id", "topic", "payload"}`) and a 32 KiB mailbox
  limit. Real-world webhooks (for example GitHub `pull_request` events at
  60-150 KiB) exceed that ceiling.

  Top-level `"_webhook"` is reserved for server metadata and stripped from
  inbound objects before passthrough or compaction.

  Small JSON objects whose full event envelope fits within `<= 16 KiB`,
  payload node count `<= 4000`, and payload depth `<= 31` (envelope depth
  `<= 32`) pass through unchanged when no webhook routing header is present.
  When a routing header is present, `"_webhook" => %{"headers" => ...}` is
  attached if the full envelope still fits within 16 KiB and 4000 nodes;
  otherwise the payload is compacted.

  Larger payloads are compacted deterministically across bounded stages to
  `<= 12 KiB` (with full envelope `<= 16 KiB`) and `<= 1024` JSON nodes while
  preserving routing metadata, priority fields, and
  `"_webhook" => %{"truncated" => true, "original_bytes" => ...}`.
  """

  @envelope_max_bytes 16 * 1024
  @passthrough_max_nodes 4_000
  @passthrough_max_payload_depth 31
  @target_max_bytes 12 * 1024
  @target_max_nodes 1_024
  @max_header_value_bytes 128
  @max_extra_key_bytes 128
  @min_i64 -9_223_372_036_854_775_808
  @max_u64 18_446_744_073_709_551_615
  @serde_f64_max_bytes 24

  @allowed_headers [
    "x-github-event",
    "x-github-delivery",
    "x-gitlab-event",
    "x-event-key",
    "x-linear-event",
    "x-webhook-event",
    "x-delivery-id",
    "user-agent"
  ]

  @routing_headers [
    "x-github-event",
    "x-gitlab-event",
    "x-linear-event",
    "x-event-key",
    "x-webhook-event"
  ]

  @priority_scalar_keys [
    "action",
    "event",
    "type",
    "ref",
    "ref_type",
    "before",
    "after",
    "number",
    "id",
    "iid",
    "key",
    "identifier",
    "state",
    "status",
    "conclusion",
    "draft",
    "merged",
    "mergeable",
    "title",
    "name",
    "full_name",
    "login",
    "username",
    "sha",
    "label",
    "html_url",
    "url",
    "diff_url",
    "patch_url",
    "download_url",
    "created_at",
    "updated_at"
  ]

  @priority_container_keys [
    "repository",
    "pull_request",
    "issue",
    "comment",
    "review",
    "sender",
    "head",
    "base",
    "user",
    "author",
    "assignee",
    "workflow_run",
    "check_suite",
    "installation",
    "organization",
    "data"
  ]

  @priority_keys Enum.sort(@priority_scalar_keys ++ @priority_container_keys)
  @priority_key_set MapSet.new(@priority_keys)

  @core_urls MapSet.new(["html_url", "url", "diff_url", "patch_url", "download_url"])
  @noise_keys MapSet.new(["node_id", "gravatar_id", "avatar_url", "permissions", "topics"])
  @long_text_keys MapSet.new(["body", "description"])

  @stages [
    %{
      max_depth: 4,
      body_str_max: 512,
      str_max: 256,
      list_max: 5,
      priority_only: false,
      max_extra_keys: 24,
      node_budget: 900
    },
    %{
      max_depth: 4,
      body_str_max: 256,
      str_max: 128,
      list_max: 3,
      priority_only: false,
      max_extra_keys: 12,
      node_budget: 700
    },
    %{
      max_depth: 4,
      body_str_max: 192,
      str_max: 128,
      list_max: 3,
      priority_only: true,
      max_extra_keys: 0,
      node_budget: 500
    },
    %{
      max_depth: 2,
      body_str_max: 128,
      str_max: 96,
      list_max: 2,
      priority_only: true,
      max_extra_keys: 0,
      node_budget: 300
    }
  ]

  @doc "Maximum encoded bytes allowed for a full spinfoam event envelope."
  @spec envelope_max_bytes() :: pos_integer()
  def envelope_max_bytes, do: @envelope_max_bytes

  @doc "Lowercase HTTP header names accepted for webhook metadata passthrough."
  @spec allowed_headers() :: [String.t()]
  def allowed_headers, do: @allowed_headers

  @doc "Lowercase HTTP header names that identify webhook event routing."
  @spec routing_headers() :: [String.t()]
  def routing_headers, do: @routing_headers

  @doc """
  Filter and normalize webhook headers to the allowlist, dropping invalid UTF-8
  values, trimming whitespace, and truncating each value to at most 128 bytes on
  a valid UTF-8 boundary.
  """
  @spec sanitize_headers(map() | [{String.t(), String.t()}] | nil) :: %{String.t() => String.t()}
  def sanitize_headers(nil), do: %{}

  def sanitize_headers(headers) when is_map(headers) do
    headers
    |> Enum.to_list()
    |> sanitize_headers()
  end

  def sanitize_headers(headers) when is_list(headers) do
    Enum.reduce(headers, %{}, fn
      {key, value}, acc when is_binary(key) and is_binary(value) ->
        down = String.downcase(key)

        if down in @allowed_headers and not Map.has_key?(acc, down) and String.valid?(value) do
          trimmed = value |> String.trim() |> truncate_utf8(@max_header_value_bytes)
          if trimmed == "", do: acc, else: Map.put(acc, down, trimmed)
        else
          acc
        end

      _, acc ->
        acc
    end)
  end

  def sanitize_headers(_), do: %{}

  @doc """
  Truncate a binary to at most `max_bytes` bytes on a valid UTF-8 boundary.
  Always returns valid UTF-8, even when `byte_size(str) <= max_bytes`.
  """
  @spec truncate_utf8(String.t(), non_neg_integer()) :: String.t()
  def truncate_utf8(str, max_bytes)
      when is_binary(str) and is_integer(max_bytes) and max_bytes >= 0 do
    if byte_size(str) <= max_bytes and String.valid?(str) do
      str
    else
      len = utf8_prefix_len(str, max_bytes, 0)
      binary_part(str, 0, len)
    end
  end

  def truncate_utf8(_, _), do: ""

  @doc "Count JSON AST nodes in a decoded term (scalars=1, lists=1+sum, maps=1+sum)."
  @spec node_count(term()) :: pos_integer()
  def node_count(term) when is_map(term) do
    Enum.reduce(term, 1, fn {_k, v}, acc -> acc + node_count(v) end)
  end

  def node_count(term) when is_list(term) do
    Enum.reduce(term, 1, fn v, acc -> acc + node_count(v) end)
  end

  def node_count(_scalar), do: 1

  @doc """
  Encoded byte size of the full spinfoam event envelope
  `%{"event_id" => event_id, "topic" => topic, "payload" => payload}`.
  """
  @spec envelope_encoded_bytes(String.t(), String.t(), term()) ::
          {:ok, non_neg_integer()} | :error
  def envelope_encoded_bytes(event_id, topic, payload) do
    encode_size(%{"event_id" => event_id, "topic" => topic, "payload" => payload})
  end

  @doc """
  Conservative upper bound on the full spinfoam event envelope byte size for
  webhook/Composio compaction decisions.

  Ordinary floats (without `e`/`E` in `Jason.encode!/1`) and `i64`/`u64`
  integers add 0 bytes. Only scientific-notation floats and out-of-64-bit
  integers that `serde_json` 1.0.151 / `ryu` can format longer than `Jason`
  contribute their expansion delta.
  """
  @spec envelope_upper_bound_bytes(String.t(), String.t(), term()) ::
          {:ok, non_neg_integer()} | :error
  def envelope_upper_bound_bytes(event_id, topic, payload) do
    case envelope_encoded_bytes(event_id, topic, payload) do
      {:ok, bytes} -> {:ok, bytes + numeric_expansion_bytes(payload)}
      :error -> :error
    end
  end

  @doc """
  Total byte expansion margin for JSON numbers in `term` that `serde_json` /
  `ryu` may serialize longer than `Jason`.
  """
  @spec numeric_expansion_bytes(term()) :: non_neg_integer()
  def numeric_expansion_bytes(term) when is_float(term) do
    float_expansion_bytes(term)
  end

  def numeric_expansion_bytes(term)
      when is_integer(term) and (term > @max_u64 or term < @min_i64) do
    jason_len = term |> Integer.to_string() |> byte_size()
    max(0, @serde_f64_max_bytes - jason_len)
  end

  def numeric_expansion_bytes(term) when is_map(term) do
    Enum.reduce(term, 0, fn {_k, v}, acc -> acc + numeric_expansion_bytes(v) end)
  end

  def numeric_expansion_bytes(term) when is_list(term) do
    Enum.reduce(term, 0, fn v, acc -> acc + numeric_expansion_bytes(v) end)
  end

  def numeric_expansion_bytes(_other), do: 0

  defp float_expansion_bytes(f) do
    encoded = Jason.encode!(f)

    if String.contains?(encoded, ["e", "E"]),
      do: max(0, @serde_f64_max_bytes - byte_size(encoded)),
      else: 0
  end

  @doc """
  Normalize and, when needed, deterministically compact `payload` with optional
  allowlisted `headers` and envelope options (`event_id`, `topic`). Never raises
  and always returns a JSON-encodable term.
  """
  @spec compact(term(), map() | [{String.t(), String.t()}] | nil, keyword()) :: term()
  def compact(payload, headers \\ %{}, opts \\ []) do
    safe_headers = sanitize_headers(headers)
    event_id = opts |> Keyword.get(:event_id, "") |> safe_envelope_string()
    topic = opts |> Keyword.get(:topic, "webhook") |> safe_envelope_string()

    result =
      case encode_size(payload) do
        {:ok, raw_bytes} ->
          compact_encoded(payload, raw_bytes, safe_headers, event_id, topic)

        :error ->
          %{"_webhook" => webhook_meta(0, safe_headers)}
      end

    ensure_encodable(result, safe_headers)
  rescue
    _ ->
      %{"_webhook" => %{"truncated" => true, "original_bytes" => 0}}
  end

  defp compact_encoded(payload, raw_bytes, headers, event_id, topic) when is_map(payload) do
    # Top-level `_webhook` is server-reserved; strip any inbound value first.
    clean_payload = Map.delete(payload, "_webhook")

    if fits_passthrough?(clean_payload, event_id, topic) do
      passthrough_or_compact(clean_payload, raw_bytes, headers, event_id, topic)
    else
      compact_large_map(clean_payload, raw_bytes, headers, event_id, topic)
    end
  end

  defp compact_encoded(payload, raw_bytes, headers, event_id, topic) do
    if fits_passthrough?(payload, event_id, topic) do
      payload
    else
      %{"_webhook" => webhook_meta(raw_bytes, headers)}
    end
  end

  defp fits_passthrough?(payload, event_id, topic) do
    case envelope_encoded_bytes(event_id, topic, payload) do
      {:ok, env_bytes} when env_bytes <= @envelope_max_bytes ->
        if within_node_and_depth_limit?(
             payload,
             @passthrough_max_nodes,
             @passthrough_max_payload_depth
           ) do
          env_bytes + numeric_expansion_bytes(payload) <= @envelope_max_bytes
        else
          false
        end

      _ ->
        false
    end
  end

  defp passthrough_or_compact(clean_payload, raw_bytes, headers, event_id, topic) do
    if not has_routing_header?(headers) do
      clean_payload
    else
      with_meta = Map.put(clean_payload, "_webhook", %{"headers" => headers})

      if fits_passthrough?(with_meta, event_id, topic) do
        with_meta
      else
        compact_large_map(clean_payload, raw_bytes, headers, event_id, topic)
      end
    end
  end

  defp compact_large_map(payload, raw_bytes, headers, event_id, topic) do
    meta = webhook_meta(raw_bytes, headers)

    Enum.find_value(@stages, fn stage ->
      {compacted, _remaining} = compact_map(payload, 0, stage, stage.node_budget)
      candidate = Map.put(compacted, "_webhook", meta)
      if fits_target?(candidate, event_id, topic), do: candidate, else: nil
    end) || fallback_top_scalars(payload, meta, event_id, topic)
  end

  defp fallback_top_scalars(payload, meta, event_id, topic) do
    scalars =
      Enum.reduce(@priority_scalar_keys, %{}, fn key, acc ->
        case Map.fetch(payload, key) do
          {:ok, value} when is_binary(value) ->
            Map.put(acc, key, truncate_utf8(value, 64))

          {:ok, value} when is_number(value) or is_boolean(value) or is_nil(value) ->
            Map.put(acc, key, value)

          _ ->
            acc
        end
      end)

    candidate = Map.put(scalars, "_webhook", meta)
    if fits_target?(candidate, event_id, topic), do: candidate, else: %{"_webhook" => meta}
  end

  defp compact_map(_map, depth, %{max_depth: max_depth}, budget)
       when depth > max_depth or budget <= 1 do
    {%{}, max(budget - 1, 0)}
  end

  defp compact_map(map, depth, opts, budget) do
    # 1 node for this map itself
    budget = budget - 1

    # Always pull priority keys first in deterministic order (O(1) map lookups).
    {acc, budget} =
      Enum.reduce_while(@priority_keys, {%{}, budget}, fn key, {acc, rem_budget} ->
        if rem_budget <= 0 do
          {:halt, {acc, 0}}
        else
          case Map.fetch(map, key) do
            {:ok, value} ->
              {compacted_val, next_budget} =
                compact_value(key, value, depth + 1, opts, rem_budget)

              {:cont, {Map.put(acc, key, compacted_val), next_budget}}

            :error ->
              {:cont, {acc, rem_budget}}
          end
        end
      end)

    if opts.priority_only or opts.max_extra_keys <= 0 or budget <= 0 do
      {acc, budget}
    else
      extra_keys = select_extra_keys(map, opts.max_extra_keys)

      Enum.reduce_while(extra_keys, {acc, budget}, fn key, {acc, rem_budget} ->
        if rem_budget <= 0 do
          {:halt, {acc, 0}}
        else
          value = Map.fetch!(map, key)
          {compacted_val, next_budget} = compact_value(key, value, depth + 1, opts, rem_budget)
          {:cont, {Map.put(acc, key, compacted_val), next_budget}}
        end
      end)
    end
  end

  defp select_extra_keys(map, max_extra) do
    map
    |> Map.keys()
    |> Enum.filter(&keep_extra_key?/1)
    |> Enum.sort()
    |> Enum.take(max_extra)
  end

  defp keep_extra_key?(key) when is_binary(key) do
    byte_size(key) <= @max_extra_key_bytes and
      String.valid?(key) and
      key != "_webhook" and
      not MapSet.member?(@priority_key_set, key) and
      not noise_key?(key)
  end

  defp keep_extra_key?(_), do: false

  defp noise_key?(key) do
    MapSet.member?(@noise_keys, key) or
      (String.ends_with?(key, "_url") and not MapSet.member?(@core_urls, key))
  end

  defp compact_value(key, value, _depth, opts, budget) when is_binary(value) do
    limit = if MapSet.member?(@long_text_keys, key), do: opts.body_str_max, else: opts.str_max
    {truncate_utf8(value, limit), max(budget - 1, 0)}
  end

  defp compact_value(_key, value, _depth, _opts, budget)
       when is_number(value) or is_boolean(value) or is_nil(value) do
    {value, max(budget - 1, 0)}
  end

  defp compact_value(_key, value, depth, opts, budget) when is_map(value) do
    if depth > opts.max_depth or budget <= 1 do
      {%{}, max(budget - 1, 0)}
    else
      compact_map(value, depth, opts, budget)
    end
  end

  defp compact_value(key, value, depth, opts, budget) when is_list(value) do
    if depth > opts.max_depth or budget <= 1 do
      {[], max(budget - 1, 0)}
    else
      # 1 node for the list itself
      budget = budget - 1

      {items_rev, next_budget} =
        value
        |> Enum.take(opts.list_max)
        |> Enum.reduce_while({[], budget}, fn item, {acc, rem_budget} ->
          if rem_budget <= 0 do
            {:halt, {acc, 0}}
          else
            {compacted_item, rem2} = compact_value(key, item, depth + 1, opts, rem_budget)
            {:cont, {[compacted_item | acc], rem2}}
          end
        end)

      {Enum.reverse(items_rev), next_budget}
    end
  end

  defp compact_value(_key, _other, _depth, _opts, budget), do: {nil, max(budget - 1, 0)}

  defp fits_target?(term, event_id, topic) do
    with {:ok, payload_bytes} when payload_bytes <= @target_max_bytes <- encode_size(term),
         {:ok, env_bytes} when env_bytes <= @envelope_max_bytes <-
           envelope_upper_bound_bytes(event_id, topic, term) do
      within_node_and_depth_limit?(term, @target_max_nodes, @passthrough_max_payload_depth)
    else
      _ -> false
    end
  end

  defp ensure_encodable(term, safe_headers) do
    case Jason.encode(term) do
      {:ok, _} -> term
      {:error, _} -> %{"_webhook" => webhook_meta(0, safe_headers)}
    end
  end

  defp safe_envelope_string(val) when is_binary(val), do: truncate_utf8(val, 128)
  defp safe_envelope_string(_), do: ""

  defp webhook_meta(raw_bytes, headers) do
    base = %{"truncated" => true, "original_bytes" => raw_bytes}
    if map_size(headers) > 0, do: Map.put(base, "headers", headers), else: base
  end

  defp has_routing_header?(headers) do
    Enum.any?(@routing_headers, &Map.has_key?(headers, &1))
  end

  defp encode_size(term) do
    case Jason.encode(term) do
      {:ok, encoded} -> {:ok, byte_size(encoded)}
      {:error, _} -> :error
    end
  rescue
    _ -> :error
  end

  defp within_node_and_depth_limit?(term, max_nodes, max_depth) do
    case count_bounded(term, 0, max_depth, max_nodes) do
      {:ok, _remaining} -> true
      :exceeded -> false
    end
  end

  defp count_bounded(_term, depth, max_depth, _remaining) when depth > max_depth, do: :exceeded
  defp count_bounded(_term, _depth, _max_depth, remaining) when remaining <= 0, do: :exceeded

  defp count_bounded(term, depth, max_depth, remaining) when is_map(term) do
    Enum.reduce_while(term, {:ok, remaining - 1}, fn {_k, v}, {:ok, rem} ->
      case count_bounded(v, depth + 1, max_depth, rem) do
        {:ok, next_rem} -> {:cont, {:ok, next_rem}}
        :exceeded -> {:halt, :exceeded}
      end
    end)
  end

  defp count_bounded(term, depth, max_depth, remaining) when is_list(term) do
    Enum.reduce_while(term, {:ok, remaining - 1}, fn v, {:ok, rem} ->
      case count_bounded(v, depth + 1, max_depth, rem) do
        {:ok, next_rem} -> {:cont, {:ok, next_rem}}
        :exceeded -> {:halt, :exceeded}
      end
    end)
  end

  defp count_bounded(_scalar, _depth, _max_depth, remaining), do: {:ok, remaining - 1}

  defp utf8_prefix_len(<<char::utf8, rest::binary>>, max_bytes, acc) do
    len = byte_size(<<char::utf8>>)

    if acc + len <= max_bytes do
      utf8_prefix_len(rest, max_bytes, acc + len)
    else
      acc
    end
  end

  defp utf8_prefix_len(_, _max_bytes, acc), do: acc
end
