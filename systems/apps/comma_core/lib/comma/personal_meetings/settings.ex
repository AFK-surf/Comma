defmodule Comma.PersonalMeetings.Settings do
  @moduledoc "Personal Workspace meeting bot preferences keyed by `workspace_id`."

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:workspace_id, :string, autogenerate: false}
  @timestamps_opts [
    type: :utc_datetime_usec,
    autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
  ]

  @calendar_autojoin_modes ~w(off selected organized_by_me external_only all_non_solo)
  @caption_languages ~w(auto en-US en-GB cmn-Hans-CN cmn-Hant-TW ja-JP ko-KR fr-FR de-DE es-ES es-MX ru-RU)
  @max_bot_name_length 60

  @type t :: %__MODULE__{
          workspace_id: String.t() | nil,
          user_id: String.t() | nil,
          enabled: boolean(),
          bot_name: String.t() | nil,
          caption_language: String.t(),
          calendar_autojoin_mode: String.t(),
          prefer_local_when_desktop_active: boolean(),
          retain_audio: boolean(),
          revision: pos_integer(),
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "comma_personal_meeting_settings" do
    field(:user_id, :string)
    field(:enabled, :boolean, default: false)
    field(:bot_name, :string)
    field(:caption_language, :string, default: "auto")
    field(:calendar_autojoin_mode, :string, default: "off")
    field(:prefer_local_when_desktop_active, :boolean, default: true)
    field(:retain_audio, :boolean, default: true)
    field(:revision, :integer, default: 1)

    timestamps()
  end

  def calendar_autojoin_modes, do: @calendar_autojoin_modes
  def caption_languages, do: @caption_languages
  def max_bot_name_length, do: @max_bot_name_length

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(settings, attrs) do
    settings
    |> cast(attrs, [
      :workspace_id,
      :user_id,
      :enabled,
      :bot_name,
      :caption_language,
      :calendar_autojoin_mode,
      :prefer_local_when_desktop_active,
      :retain_audio,
      :revision
    ])
    |> normalize_bot_name()
    |> validate_required([:workspace_id, :user_id, :caption_language, :calendar_autojoin_mode])
    |> validate_bot_name()
    |> validate_inclusion(:caption_language, @caption_languages)
    |> validate_inclusion(:calendar_autojoin_mode, @calendar_autojoin_modes)
    |> validate_number(:revision, greater_than_or_equal_to: 1)
  end

  @spec sanitize_bot_name(term()) :: {:ok, String.t() | nil} | {:error, :invalid_bot_name}
  def sanitize_bot_name(nil), do: {:ok, nil}

  def sanitize_bot_name(value) when is_binary(value) do
    trimmed =
      value
      |> String.replace(~r/[\x00-\x1F\x7F]+/u, " ")
      |> String.trim()

    cond do
      trimmed == "" -> {:ok, nil}
      String.length(trimmed) > @max_bot_name_length -> {:error, :invalid_bot_name}
      true -> {:ok, trimmed}
    end
  end

  def sanitize_bot_name(_value), do: {:error, :invalid_bot_name}

  defp normalize_bot_name(changeset) do
    case fetch_change(changeset, :bot_name) do
      {:ok, value} ->
        case sanitize_bot_name(value) do
          {:ok, clean} -> put_change(changeset, :bot_name, clean)
          {:error, :invalid_bot_name} -> add_error(changeset, :bot_name, "is invalid")
        end

      :error ->
        changeset
    end
  end

  defp validate_bot_name(changeset) do
    validate_change(changeset, :bot_name, fn :bot_name, value ->
      if is_nil(value) or (is_binary(value) and String.length(value) <= @max_bot_name_length),
        do: [],
        else: [bot_name: "must be at most #{@max_bot_name_length} characters"]
    end)
  end
end
