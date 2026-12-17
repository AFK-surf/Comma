defmodule SalixVoice.LiveControl.HandoffPort do
  @moduledoc "Accept a single delegation after the session releases its screen lease."
  @callback delegate(map(), map()) :: :ok | {:ok, term()} | {:error, term()}

  def sensitive?(text),
    do: Regex.match?(~r/salix_(?:vk|conn|gk|ak)_|data:image\/|jpeg_base64/i, text)

  def notice(req) do
    inputs =
      (req[:typed_inputs] || [])
      |> Enum.map(&String.downcase(line(&1)))
      |> Enum.reject(&(&1 == ""))

    %{
      command_id: req.command_id,
      reason: clean(req.reason, inputs, "complex"),
      summary: clean(req.summary, inputs, "Handed off to Worker")
    }
  end

  defp line(text), do: text |> String.replace(~r/[\s\p{Cc}\p{Z}]+/u, " ") |> String.trim()

  defp clean(text, inputs, fallback) do
    value = line(text)

    if value == "" or sensitive?(value) or value =~ ~r/bearer\s+\S+/i or
         String.contains?(String.downcase(value), inputs),
       do: fallback,
       else: String.slice(value, 0, 240)
  end
end
