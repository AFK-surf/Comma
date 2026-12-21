defmodule SalixAgent.OwnerOrigin do
  @moduledoc """
  G1 direct-owner origin guard shared by `SalixAgent.Tools.PersonalIMSend`,
  `SalixAgent.StandingMemoryContext` (G2), and `SalixAgent.StandingMemory.Consolidator` (G1).

  `direct_owner_origin?/3` passes iff an origin is a direct, interactive,
  human-authored Comma home-chat message from the workspace's sole owner
  (`{:comma_user, uid}`), carrying `owner_comma_interaction_v1: true`, matching
  `router_conversation_id`, and not originating from a schedule, loop, external
  chat, guest, or task request.

  `standing_memory_owner_origin?/5` always accepts `direct_owner_origin?/3`, and
  in personal Workspaces (`workspace_kind == "standard"`) also accepts a
  human-authored 1:1 provider DM (`{:provider_user, connect_id, subject_id}`)
  verified as the sole owner's linked identity.
  """

  alias SalixAgent.Principal

  @doc "Whether a single trusted origin passes G1 for `(uid, router_conv_id)`."
  @spec direct_owner_origin?(term(), String.t(), String.t()) :: boolean()
  def direct_owner_origin?(
        %{
          "provider" => "internal",
          "source_actor_type" => "user",
          "conversation_kind" => "user_chat",
          "owner_comma_interaction_v1" => true,
          "conversation_id" => cid
        } = origin,
        uid,
        router_conv_id
      )
      when is_binary(cid) and cid != "" and is_binary(uid) and uid != "" and
             is_binary(router_conv_id) and router_conv_id != "" do
    is_nil(origin["task_schedule"]) and
      cid == router_conv_id and
      Principal.human_authored?(origin) and
      Principal.from_origin(origin) == {:comma_user, uid}
  end

  def direct_owner_origin?(_origin, _uid, _router_conv_id), do: false

  @doc """
  Whether every origin in `origins` (non-empty list) passes G1 for
  `(uid, router_conv_id)`. Mixed batches, external chats, schedules, loops,
  and colleague task requests all fail closed.
  """
  @spec all_direct_owner_origins?(term(), String.t(), String.t()) :: boolean()
  def all_direct_owner_origins?(origins, uid, router_conv_id)
      when is_list(origins) and origins != [] and is_binary(uid) and uid != "" and
             is_binary(router_conv_id) and router_conv_id != "" do
    Enum.all?(origins, &direct_owner_origin?(&1, uid, router_conv_id))
  end

  def all_direct_owner_origins?(_origins, _uid, _router_conv_id), do: false

  @doc """
  Zero-I/O structural preflight before looking up eligibility or storage:
  rejects empty origins, non-internal providers, schedules, loops, external
  chats, mixed batches, and non-Comma-user origins immediately.
  """
  @spec all_direct_owner_origins_preflight?(term(), String.t() | nil) :: boolean()
  def all_direct_owner_origins_preflight?(origins, expected_router_conv_id \\ nil)

  def all_direct_owner_origins_preflight?(origins, expected_router_conv_id)
      when is_list(origins) and origins != [] do
    Enum.all?(origins, &direct_owner_origin_preflight?(&1, expected_router_conv_id))
  end

  def all_direct_owner_origins_preflight?(_origins, _expected_router_conv_id), do: false

  @doc """
  Zero-I/O structural preflight for Standing Memory: accepts a non-empty list
  where every origin is either a direct internal Home-chat owner message or a
  human-authored 1:1 provider DM (`{:provider_user, connect_id, subject_id}`).
  Team Workspaces still reject provider DMs during owner verification.
  """
  @spec all_standing_memory_origins_preflight?(term(), String.t() | nil) :: boolean()
  def all_standing_memory_origins_preflight?(origins, expected_router_conv_id \\ nil)

  def all_standing_memory_origins_preflight?(origins, expected_router_conv_id)
      when is_list(origins) and origins != [] do
    Enum.all?(origins, fn origin ->
      direct_owner_origin_preflight?(origin, expected_router_conv_id) or
        personal_dm_origin_preflight?(origin)
    end)
  end

  def all_standing_memory_origins_preflight?(_origins, _expected_router_conv_id), do: false

  @doc """
  Returns `{:ok, {connect_id, subject_id}}` when `origin` is a human-authored
  1:1 provider DM eligible for personal-workspace Standing Memory owner lookup,
  or `:error` otherwise.
  """
  @spec personal_dm_principal(term(), String.t() | nil) ::
          {:ok, {String.t(), String.t()}} | :error
  def personal_dm_principal(origin, "standard") do
    if personal_dm_origin_preflight?(origin) do
      {:provider_user, connect_id, subject_id} = Principal.from_origin(origin)
      {:ok, {connect_id, subject_id}}
    else
      :error
    end
  end

  def personal_dm_principal(_origin, _workspace_kind), do: :error

  @doc """
  Whether a single trusted origin is authorized for Standing Memory:
  always accepts `direct_owner_origin?/3`; in personal Workspaces
  (`workspace_kind == "standard"`), also accepts a human-authored 1:1 DM from
  the sole owner's verified linked provider identity.
  """
  @spec standing_memory_owner_origin?(
          term(),
          String.t(),
          String.t(),
          String.t() | nil,
          (String.t(), String.t() -> boolean())
        ) :: boolean()
  def standing_memory_owner_origin?(origin, uid, router_conv_id, workspace_kind, verify_fn)
      when is_function(verify_fn, 2) do
    if direct_owner_origin?(origin, uid, router_conv_id) do
      true
    else
      case personal_dm_principal(origin, workspace_kind) do
        {:ok, {connect_id, subject_id}} -> verify_fn.(connect_id, subject_id) == true
        :error -> false
      end
    end
  end

  def standing_memory_owner_origin?(_origin, _uid, _router_conv_id, _workspace_kind, _verify_fn),
    do: false

  @doc """
  Whether every origin in `origins` (non-empty list) passes
  `standing_memory_owner_origin?/5`.
  """
  @spec all_standing_memory_owner_origins?(
          term(),
          String.t(),
          String.t(),
          String.t() | nil,
          (String.t(), String.t() -> boolean())
        ) :: boolean()
  def all_standing_memory_owner_origins?(origins, uid, router_conv_id, workspace_kind, verify_fn)
      when is_list(origins) and origins != [] and is_function(verify_fn, 2) do
    Enum.all?(
      origins,
      &standing_memory_owner_origin?(&1, uid, router_conv_id, workspace_kind, verify_fn)
    )
  end

  def all_standing_memory_owner_origins?(
        _origins,
        _uid,
        _router_conv_id,
        _workspace_kind,
        _verify_fn
      ),
      do: false

  defp direct_owner_origin_preflight?(
         %{
           "provider" => "internal",
           "source_actor_type" => "user",
           "conversation_kind" => "user_chat",
           "owner_comma_interaction_v1" => true,
           "conversation_id" => cid
         } = origin,
         expected_router_conv_id
       )
       when is_binary(cid) and cid != "" do
    conv_ok? =
      not is_binary(expected_router_conv_id) or expected_router_conv_id == "" or
        cid == expected_router_conv_id

    is_nil(origin["task_schedule"]) and
      conv_ok? and
      Principal.human_authored?(origin) and
      match?(
        {:comma_user, uid} when is_binary(uid) and uid != "",
        Principal.from_origin(origin)
      )
  end

  defp direct_owner_origin_preflight?(_origin, _expected_router_conv_id), do: false

  defp personal_dm_origin_preflight?(origin) when is_map(origin) do
    is_nil(origin["task_schedule"]) and
      Principal.human_authored?(origin) and
      Principal.direct_dm_origin?(origin) and
      match?(
        {:provider_user, connect_id, subject_id}
        when is_binary(connect_id) and connect_id != "" and is_binary(subject_id) and
               subject_id != "",
        Principal.from_origin(origin)
      )
  end

  defp personal_dm_origin_preflight?(_origin), do: false

  @doc "Extracts the trusted origin map from a stored session history message record."
  @spec record_origin(map()) :: map() | nil
  def record_origin(%{"trusted_origin" => origin}) when is_map(origin), do: origin

  def record_origin(%{"do_not_send_to_llm" => %{"trusted_origin" => origin}}) when is_map(origin),
    do: origin

  def record_origin(_), do: nil

  @doc "Extracts a positive integer queue_id from a stored record's `accepted_input`, if present."
  @spec record_queue_id(map()) :: pos_integer() | nil
  def record_queue_id(%{"accepted_input" => accepted}), do: extract_queue_id(accepted)
  def record_queue_id(%{accepted_input: accepted}), do: extract_queue_id(accepted)
  def record_queue_id(_), do: nil

  defp extract_queue_id({qid, _, _, _}) when is_integer(qid) and qid > 0, do: qid
  defp extract_queue_id([qid | _]) when is_integer(qid) and qid > 0, do: qid
  defp extract_queue_id(%{"queue_id" => qid}) when is_integer(qid) and qid > 0, do: qid
  defp extract_queue_id(%{queue_id: qid}) when is_integer(qid) and qid > 0, do: qid
  defp extract_queue_id(_), do: nil

  @doc """
  Returns `true` when `data` is eligible after `scanned_through_queue_id`.
  Queued records with `queue_id <= scanned_through_queue_id` (enqueued before a
  standing-memory toggle) are excluded; non-queued records without `accepted_input`
  pass through.
  """
  @spec eligible_after_queue_watermark?(map(), non_neg_integer()) :: boolean()
  def eligible_after_queue_watermark?(data, scanned_through_queue_id)
      when is_map(data) and is_integer(scanned_through_queue_id) and scanned_through_queue_id > 0 do
    case record_queue_id(data) do
      qid when is_integer(qid) and qid > 0 -> qid > scanned_through_queue_id
      _ -> true
    end
  end

  def eligible_after_queue_watermark?(_data, _scanned_through_queue_id), do: true

  @doc """
  Canonical G1 owner-text sanitizer shared by `StandingMemory.Consolidator` and
  `StandingMemoryContext`.

  Decodes canonical JSON content-block arrays (keeping only `"text"` blocks),
  normalizes line endings, and performs a single-pass O(n) whole-text scan
  (`:binary.match`) that skips `>` quote lines at depth 0 without altering
  `<forwarded>` depth, strips single-line, multiline, cross-block, nested, and
  unclosed `<forwarded>...</forwarded>` tags fail-closed, and collapses
  remaining whitespace.
  """
  @spec sanitize_owner_text(term()) :: String.t()
  def sanitize_owner_text(content) do
    content
    |> extract_raw_text()
    |> normalize_line_endings()
    |> scan_owner_text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp extract_raw_text(text) when is_binary(text) do
    trimmed = String.trim(text)

    if String.starts_with?(trimmed, "[") and String.ends_with?(trimmed, "]") do
      case Jason.decode(trimmed) do
        {:ok, [_ | _] = blocks} ->
          if Enum.all?(blocks, fn b -> is_map(b) and is_binary(b["type"]) end) do
            extract_blocks_text(blocks)
          else
            text
          end

        _ ->
          text
      end
    else
      text
    end
  end

  defp extract_raw_text(blocks) when is_list(blocks), do: extract_blocks_text(blocks)
  defp extract_raw_text(_), do: ""

  defp extract_blocks_text(blocks) do
    blocks
    |> Enum.map(fn
      %{"type" => "text", "text" => t} when is_binary(t) -> t
      %{"text" => t} = block when is_binary(t) and not is_map_key(block, "type") -> t
      _ -> ""
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp normalize_line_endings(text) do
    text
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
  end

  defp scan_owner_text(text) do
    text
    |> do_scan(0, true, [])
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp do_scan("", _depth, _line_start?, acc), do: acc

  defp do_scan(rest, 0, true, acc) do
    if quote_line_start?(rest) do
      after_line = skip_to_next_line(rest)
      next_acc = if acc == [], do: acc, else: [" " | acc]
      do_scan(after_line, 0, true, next_acc)
    else
      do_scan(rest, 0, false, acc)
    end
  end

  defp do_scan(<<"\n", rest::binary>>, depth, _line_start?, acc) do
    next_acc = if depth == 0, do: [" " | acc], else: acc
    do_scan(rest, depth, true, next_acc)
  end

  defp do_scan(<<"<", tail::binary>> = rest, depth, _line_start?, acc) do
    case match_forwarded_tag(rest) do
      {:open, after_gt} ->
        do_scan(after_gt, depth + 1, false, acc)

      :unclosed_open ->
        acc

      {:close, after_gt} ->
        do_scan(after_gt, max(depth - 1, 0), false, acc)

      :none ->
        next_acc = if depth == 0, do: ["<" | acc], else: acc
        do_scan(tail, depth, false, next_acc)
    end
  end

  defp do_scan(rest, depth, _line_start?, acc) do
    case :binary.match(rest, ["\n", "<"]) do
      {pos, _len} ->
        chunk = binary_part(rest, 0, pos)
        tail = binary_part(rest, pos, byte_size(rest) - pos)
        next_acc = if depth == 0, do: [chunk | acc], else: acc
        do_scan(tail, depth, false, next_acc)

      :nomatch ->
        if depth == 0, do: [rest | acc], else: acc
    end
  end

  defp quote_line_start?(<<" ", rest::binary>>), do: quote_line_start?(rest)
  defp quote_line_start?(<<"\t", rest::binary>>), do: quote_line_start?(rest)
  defp quote_line_start?(<<">", _rest::binary>>), do: true
  defp quote_line_start?(_), do: false

  defp skip_to_next_line(rest) do
    case :binary.match(rest, "\n") do
      {pos, 1} -> binary_part(rest, pos + 1, byte_size(rest) - pos - 1)
      :nomatch -> ""
    end
  end

  defp match_forwarded_tag(rest) do
    size = byte_size(rest)

    cond do
      size >= 10 and String.downcase(binary_part(rest, 0, 10)) == "<forwarded" ->
        after_name = binary_part(rest, 10, size - 10)

        case after_name do
          "" ->
            :unclosed_open

          <<c, _::binary>> when c in [?>, ?\s, ?\t, ?\n] ->
            case :binary.match(after_name, ">") do
              {gt_pos, 1} ->
                {:open, binary_part(after_name, gt_pos + 1, byte_size(after_name) - gt_pos - 1)}

              :nomatch ->
                :unclosed_open
            end

          _ ->
            :none
        end

      size >= 11 and String.downcase(binary_part(rest, 0, 11)) == "</forwarded" ->
        skip_ws_to_gt(binary_part(rest, 11, size - 11))

      true ->
        :none
    end
  end

  defp skip_ws_to_gt(<<" ", rest::binary>>), do: skip_ws_to_gt(rest)
  defp skip_ws_to_gt(<<"\t", rest::binary>>), do: skip_ws_to_gt(rest)
  defp skip_ws_to_gt(<<"\n", rest::binary>>), do: skip_ws_to_gt(rest)
  defp skip_ws_to_gt(<<">", rest::binary>>), do: {:close, rest}
  defp skip_ws_to_gt(_), do: :none
end
