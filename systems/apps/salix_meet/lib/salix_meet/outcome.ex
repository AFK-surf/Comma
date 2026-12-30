defmodule SalixMeet.Outcome do
  @moduledoc """
  Provider-confirmed meeting endings. Never infer a denial from a timeout or
  transport error. Contract: docs/meetings-calendar.md.
  """
  @codes ~w(admission_denied meeting_full removed_from_meeting admission_timeout meet-rejected)
  defguard is_outcome(code) when code in @codes

  def normalize(code) when code in @codes, do: code
  def normalize(_), do: nil

  def no_retry?(code),
    do: code in ~w(admission_denied meeting_full removed_from_meeting meet-rejected)

  def partial_recording?(%{"status" => "failed", "reason_code" => "removed_from_meeting"} = state) do
    Enum.any?(~w(transcript audio), fn kind ->
      path = get_in(state, ["artifacts", kind, "path"])
      is_binary(path) and path != ""
    end)
  end

  def partial_recording?(_state), do: false

  def notice(state, locale \\ "zh-CN") do
    if partial_recording?(state),
      do:
        if(language(locale) == "en",
          do:
            "The bot was removed from the meeting. Meeting processing failed; the notes below may be incomplete.",
          else: "bot 已被移出会议。会议处理失败，以下记录可能不完整。"
        ),
      else: text(state["reason_code"], locale)
  end

  def text(code, locale \\ "zh-CN"), do: message(code, language(locale))

  defp message("admission_denied", "en"), do: "Join request was denied."
  defp message("meeting_full", "en"), do: "The meeting is full and could not be joined."
  defp message("removed_from_meeting", "en"), do: "The bot was removed from the meeting."
  defp message("admission_timeout", "en"), do: "Timed out waiting to be admitted."
  defp message("meet-rejected", "en"), do: "Google Meet declined guest entry."
  defp message("admission_denied", _), do: "入会请求被拒绝。"
  defp message("meeting_full", _), do: "会议已满，无法加入。"
  defp message("removed_from_meeting", _), do: "bot 已被移出会议。"
  defp message("admission_timeout", _), do: "等待准入超时。"
  defp message("meet-rejected", _), do: "Google Meet 拒绝访客加入。"
  defp message(_, _), do: nil

  defp language(locale) when is_binary(locale) do
    case locale |> String.trim() |> String.downcase() do
      "en" -> "en"
      "en-" <> _ -> "en"
      "en_" <> _ -> "en"
      _ -> "zh-CN"
    end
  end

  defp language(_), do: "zh-CN"
end
