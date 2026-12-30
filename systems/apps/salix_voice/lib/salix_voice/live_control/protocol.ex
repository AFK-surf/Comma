defmodule SalixVoice.LiveControl.Protocol do
  @moduledoc "comma.cua.v1 frames and model actions. Only screen points cross the device port."
  @fields %{
    "click" => ~w(x y),
    "double_click" => ~w(x y),
    "right_click" => ~w(x y),
    "drag" => ~w(x y x2 y2),
    "zoom" => ~w(x y x2 y2),
    "scroll" => ~w(x y dx dy),
    "type" => ~w(text),
    "key" => ~w(key),
    "open_app" => ~w(name),
    "open_url" => ~w(url),
    "system" => ~w(action),
    "wait" => [],
    "batch" => ~w(steps),
    "done" => ~w(say),
    "handoff" => ~w(reason summary)
  }
  @batch_step_types ~w(
    click double_click right_click drag scroll type key open_app open_url system wait
  )
  @wait_conditions ~w(screen_changed ax_contains ax_absent)
  @system_actions ~w(
    volume_up volume_down mute unmute set_volume
    brightness_up brightness_down play_pause next_track previous_track
  )
  def event(type, attrs \\ %{}), do: Map.put(attrs, :type, type)
  def error(code), do: event("error", %{code: code, message: String.replace(code, "_", " ")})

  def client(json) do
    with {:ok, %{"type" => type} = msg} <- Jason.decode(json),
         true <- valid_client?(type, msg),
         do: {:ok, msg},
         else: (_ -> :error)
  end

  defp valid_client?("session.start", m) do
    text?(m["device_id"]) and text?(m["environment"]) and
      m["crop"] in [nil, "active_window", "display"] and
      m["model_override"] in [nil, "claude-haiku-5-5", "gpt-6.1-terra"] and
      valid_audio?(m["audio"])
  end

  defp valid_client?("user.command", m), do: text?(m["command_id"]) and text?(m["text"])
  defp valid_client?("session.stop", m), do: is_nil(m["reason"]) or text?(m["reason"])
  defp valid_client?("frame.prefetch", m), do: is_nil(m["draft"]) or text?(m["draft"])
  defp valid_client?("audio.begin", m), do: cmd_id?(m["command_id"])
  defp valid_client?("audio.end", m), do: cmd_id?(m["command_id"])

  defp valid_client?(type, m) when type in ["audio.cancel", "user.cancel"],
    do: is_nil(m["command_id"]) or cmd_id?(m["command_id"])

  defp valid_client?(type, _), do: type == "ping"

  defp valid_audio?(nil), do: true
  defp valid_audio?(%{"format" => "pcm16_16k"} = a), do: map_size(a) == 1
  defp valid_audio?(_), do: false

  def supports?(nil, _), do: true
  def supports?(_, type) when type in ~w(done handoff), do: true
  def supports?(caps, "zoom"), do: caps["zoom_rect"]
  def supports?(caps, type), do: type in caps["actions"]

  def action(raw, capabilities \\ nil)

  def action(raw, capabilities) when is_binary(raw) do
    with {:ok, %Jason.OrderedObject{} = obj} <- decode_action(String.trim(raw)) do
      validate_action_object(obj, true, capabilities)
    else
      _ -> {:error, :invalid_action}
    end
  end

  def action(_, _), do: {:error, :invalid_action}

  # Only speculation may move the pointer. Recognize a model's point solely
  # when the session will reject it locally and ask for another action.
  defp fields("point", caps), do: unless(supports?(caps, "point"), do: ~w(x y))
  defp fields(type, _), do: @fields[type]

  defp validate_action_object(%Jason.OrderedObject{values: pairs}, top_level?, caps) do
    with %{"type" => type} = a <- Map.new(pairs),
         true <- map_size(a) == length(pairs),
         fields when is_list(fields) <- fields(type, caps),
         true <- top_level? or type in @batch_step_types,
         opt =
           if(top_level?, do: optional_fields(type), else: optional_fields(type) -- ~w(done say)),
         true <- Enum.all?(fields, &Map.has_key?(a, &1)),
         [] <- Map.keys(a) -- ["type" | fields ++ opt],
         true <-
           not top_level? or type == "done" or not Map.has_key?(a, "say") or a["done"] == true,
         true <- Map.has_key?(a, "x") == Map.has_key?(a, "y"),
         true <- valid_system?(a),
         true <- valid_wait?(a) do
      if type == "batch" do
        validate_batch(a)
      else
        if Enum.all?(a, &valid?/1),
          do: {:ok, normalize_action(a)},
          else: {:error, :invalid_action}
      end
    else
      _ -> {:error, :invalid_action}
    end
  end

  defp validate_action_object(_, _, _), do: {:error, :invalid_action}

  defp validate_batch(%{"steps" => steps} = a) when is_list(steps) do
    with true <- length(steps) in 1..6,
         true <- Enum.all?(Map.delete(a, "steps"), &valid?/1),
         {:ok, normalized_steps} <- validate_batch_steps(steps) do
      {:ok, Map.put(a, "steps", normalized_steps)}
    else
      _ -> {:error, :invalid_action}
    end
  end

  defp validate_batch(_), do: {:error, :invalid_action}

  defp validate_batch_steps(steps) do
    last_idx = length(steps) - 1

    steps
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {step, idx}, {:ok, acc} ->
      case validate_action_object(step, false, nil) do
        {:ok, %{"type" => t}} when t in ~w(open_app open_url) and idx < last_idx ->
          {:halt, {:error, :invalid_action}}

        {:ok, valid_step} ->
          {:cont, {:ok, [valid_step | acc]}}

        {:error, _} = err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp normalize_action(%{"type" => "wait", "ms" => ms} = a),
    do: Map.put(a, "ms", min(2000, max(0, ms)))

  defp normalize_action(%{"type" => "wait", "until" => _} = a) do
    timeout = Map.get(a, "timeout_ms", 1500)
    Map.put(a, "timeout_ms", min(2000, max(100, timeout)))
  end

  defp normalize_action(a), do: a

  defp optional_fields("type"), do: ~w(x y submit done say)
  defp optional_fields("system"), do: ~w(value done say)
  defp optional_fields("key"), do: ~w(repeat done say)
  defp optional_fields("wait"), do: ~w(ms until timeout_ms text)
  defp optional_fields("batch"), do: ~w(done say)

  defp optional_fields(type)
       when type in ~w(click double_click right_click drag scroll open_app open_url),
       do: ~w(done say)

  defp optional_fields(_), do: []

  defp valid_wait?(%{"type" => "wait"} = a) do
    has_ms? = Map.has_key?(a, "ms")
    has_until? = Map.has_key?(a, "until")

    cond do
      has_ms? and not has_until? ->
        is_integer(a["ms"]) and not Map.has_key?(a, "timeout_ms") and not Map.has_key?(a, "text")

      has_until? and not has_ms? ->
        timeout_ok? = not Map.has_key?(a, "timeout_ms") or is_integer(a["timeout_ms"])

        case a["until"] do
          "screen_changed" ->
            timeout_ok? and not Map.has_key?(a, "text")

          u when u in ~w(ax_contains ax_absent) ->
            timeout_ok? and is_binary(a["text"]) and byte_size(a["text"]) <= 128 and
              String.trim(a["text"]) != ""

          _ ->
            false
        end

      true ->
        false
    end
  end

  defp valid_wait?(_), do: true

  defp valid_system?(%{"type" => "system", "action" => "set_volume"} = a),
    do: is_integer(a["value"]) and a["value"] in 0..100

  defp valid_system?(%{"type" => "system", "action" => act} = a),
    do: act in @system_actions and not Map.has_key?(a, "value")

  defp valid_system?(_), do: true

  # Decode the entire suffix from the first object. Never skip a malformed candidate.
  @action_suffix ~r/\A(?:[^{}\[\]]|\[[^\[\]{}]*\])*(\{.*\})(?:\s*```)?\z/s
  defp decode_action(raw) do
    with {:error, _} <- Jason.decode(raw, objects: :ordered_objects),
         [object] <-
           Regex.run(@action_suffix, raw, capture: :all_but_first),
         do: Jason.decode(object, objects: :ordered_objects)
  end

  defp valid?({"url", url}) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: h}} -> scheme in ["http", "https"] and h not in [nil, ""]
      _ -> false
    end
  end

  defp valid?({"url", _}), do: false
  defp valid?({"done", v}), do: is_boolean(v)
  defp valid?({"submit", v}), do: is_boolean(v)
  defp valid?({"ms", v}), do: is_integer(v)
  defp valid?({"timeout_ms", v}), do: is_integer(v)
  defp valid?({"until", v}), do: v in @wait_conditions
  defp valid?({"repeat", v}), do: is_integer(v) and v in 1..20
  defp valid?({"value", v}), do: is_integer(v) and v in 0..100
  defp valid?({k, v}) when k in ~w(x y x2 y2 dx dy), do: number?(v)
  defp valid?({_, v}), do: text?(v)
  defp cmd_id?(v), do: is_binary(v) and byte_size(v) <= 128 and String.trim(v) != ""
  defp text?(v), do: is_binary(v) and byte_size(v) <= 4096 and String.trim(v) != ""
  defp number?(v), do: is_number(v) and abs(v) <= 1_000_000

  def to_screen_point(x, y, space, f), do: transform(x, y, space, f, :screen)
  def from_screen_point(x, y, space, f), do: transform(x, y, space, f, :image)

  defp transform(x, y, space, f, direction) do
    {w, h} = if space == :pixel, do: {f["image_width"], f["image_height"]}, else: {1000, 1000}

    with %{"x" => ox, "y" => oy} <- f["crop_origin_pt"],
         %{"width" => cw, "height" => ch} <- f["crop_size_pt"],
         true <- Enum.all?([x, y, ox, oy, w, h, cw, ch], &number?/1),
         true <- cw > 0 and ch > 0 and w > 0 and h > 0 do
      cond do
        direction == :image and x >= ox and y >= oy and x <= ox + cw and y <= oy + ch ->
          {:ok, {round((x - ox) / cw * w), round((y - oy) / ch * h)}}

        direction == :screen and x >= 0 and y >= 0 and x <= w and y <= h ->
          {:ok, {clamp_screen(ox, cw, x, w), clamp_screen(oy, ch, y, h)}}

        true ->
          {:error, :bounds}
      end
    else
      _ -> {:error, :bounds}
    end
  end

  defp clamp_screen(o, c, v, s), do: min(o + v / s * c, o + c - min(1.0e-3, c / 2))

  def project(%{"type" => "batch", "steps" => steps} = a, space, f) when is_list(steps) do
    steps
    |> Enum.reduce_while({:ok, []}, fn step, {:ok, acc} ->
      case project(step, space, f) do
        {:ok, projected} -> {:cont, {:ok, [projected | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, projected} -> {:ok, %{a | "steps" => Enum.reverse(projected)}}
      {:error, _} = err -> err
    end
  end

  def project(a, space, f) do
    with {:ok, a} <- point(a, space, f, "x", "y"), do: point(a, space, f, "x2", "y2")
  end

  defp point(a, space, f, x, y) when is_map_key(a, x) do
    with {:ok, {px, py}} <- to_screen_point(a[x], a[y], space, f),
         do: {:ok, %{a | x => px, y => py}}
  end

  defp point(a, _, _, _, _), do: {:ok, a}
end
