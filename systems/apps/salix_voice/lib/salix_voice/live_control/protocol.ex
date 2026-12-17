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
    "wait" => ~w(ms),
    "done" => ~w(say),
    "handoff" => ~w(reason summary)
  }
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
      m["model_override"] in [nil, "claude-haiku-5-5", "gpt-6.1-terra"]
  end

  defp valid_client?("user.command", m), do: text?(m["command_id"]) and text?(m["text"])
  defp valid_client?("session.stop", m), do: is_nil(m["reason"]) or text?(m["reason"])
  defp valid_client?("frame.prefetch", m), do: is_nil(m["draft"]) or text?(m["draft"])
  defp valid_client?(type, _), do: type in ["ping", "user.cancel"]

  def action(raw) when is_binary(raw) do
    with {:ok, %Jason.OrderedObject{values: pairs}} <- decode_action(String.trim(raw)),
         %{"type" => type} = a <- Map.new(pairs),
         true <- map_size(a) == length(pairs),
         fields when is_list(fields) <- @fields[type],
         true <- Enum.all?(fields, &Map.has_key?(a, &1)),
         [] <- Map.keys(a) -- ["type" | fields ++ optional_fields(type)],
         true <- type == "done" or not Map.has_key?(a, "say") or a["done"] == true,
         true <- Map.has_key?(a, "x") == Map.has_key?(a, "y"),
         true <- Enum.all?(a, &valid?/1) do
      {:ok, if(type == "wait", do: Map.put(a, "ms", min(2000, max(0, a["ms"]))), else: a)}
    else
      _ -> {:error, :invalid_action}
    end
  end

  def action(_), do: {:error, :invalid_action}

  defp optional_fields("type"), do: ~w(x y submit done say)

  defp optional_fields(type)
       when type in ~w(click double_click right_click drag scroll key open_app open_url),
       do: ~w(done say)

  defp optional_fields(_), do: []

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
  defp valid?({k, v}) when k in ~w(x y x2 y2 dx dy), do: number?(v)
  defp valid?({_, v}), do: text?(v)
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
          {:ok, {ox + x / w * cw, oy + y / h * ch}}

        true ->
          {:error, :bounds}
      end
    else
      _ -> {:error, :bounds}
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
