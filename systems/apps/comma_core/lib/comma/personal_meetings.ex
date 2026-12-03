defmodule Comma.PersonalMeetings do
  @moduledoc """
  Personal Workspace cloud meeting bot settings and commands.

  Only registered personal Workspaces (`kind == "standard"`) may configure or
  dispatch a personal meeting bot. Guest Workspaces and CFT Team Workspaces are
  rejected.
  """

  import Ecto.Query
  require Logger

  alias Comma.{Accounts, Repo, Workspaces}
  alias Comma.Accounts.User
  alias Comma.PersonalMeetings.Settings

  @default_max_concurrency 1
  @default_max_duration_seconds 10_800
  @max_list_limit 25

  @spec max_concurrency() :: pos_integer()
  def max_concurrency do
    SystemsRuntime.get_env(
      :comma_core,
      :personal_meeting_max_concurrency,
      @default_max_concurrency
    )
  end

  @spec max_duration_seconds() :: pos_integer()
  def max_duration_seconds do
    SystemsRuntime.get_env(
      :comma_core,
      :personal_meeting_max_duration_seconds,
      @default_max_duration_seconds
    )
  end

  @doc "Read personal meeting bot settings for an authorized personal Workspace."
  @spec get_settings(map(), map(), String.t()) :: {:ok, map()} | {:error, term()}
  def get_settings(user, session, group_id) do
    with {:ok, workspace} <- authorize_personal_group(user, session, group_id) do
      settings = fetch_settings(workspace["id"])
      {:ok, present_settings(workspace, user, settings)}
    end
  end

  @doc "Update personal meeting bot settings for an authorized personal Workspace."
  @spec update_settings(map(), map(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def update_settings(user, session, group_id, attrs) when is_map(attrs) do
    with {:ok, workspace} <- authorize_personal_group(user, session, group_id),
         {:ok, normalized} <- normalize_update_attrs(attrs) do
      workspace_id = workspace["id"]
      user_id = user["id"]
      expected_revision = normalized[:expected_revision]

      Repo.transaction(fn ->
        existing =
          Repo.one(
            from(s in Settings,
              where: s.workspace_id == ^workspace_id,
              lock: "FOR UPDATE"
            )
          )

        current_revision = if existing, do: existing.revision, else: 0

        if is_integer(expected_revision) and expected_revision != current_revision do
          Repo.rollback(:conflict)
        end

        target =
          existing ||
            %Settings{
              workspace_id: workspace_id,
              user_id: user_id,
              enabled: false,
              caption_language: "auto",
              calendar_autojoin_mode: "off",
              prefer_local_when_desktop_active: true,
              retain_audio: true,
              revision: 0
            }

        changes =
          normalized
          |> Map.delete(:expected_revision)
          |> Map.put(:workspace_id, workspace_id)
          |> Map.put(:user_id, user_id)
          |> Map.put(:revision, current_revision + 1)

        changeset = Settings.changeset(target, changes)

        case if(existing, do: Repo.update(changeset), else: Repo.insert(changeset)) do
          {:ok, saved} -> saved
          {:error, _cs} -> Repo.rollback(:invalid_personal_meeting_settings)
        end
      end)
      |> case do
        {:ok, saved} -> {:ok, present_settings(workspace, user, saved)}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def update_settings(_user, _session, _group_id, _attrs),
    do: {:error, :invalid_personal_meeting_settings}

  @doc "Dispatch a personal meeting bot directly from a signed-in Comma client."
  @spec join(map(), map(), String.t(), map()) :: {:ok, map()} | {:error, term()}
  def join(user, session, group_id, params) when is_map(params) do
    with {:ok, workspace} <- authorize_personal_group(user, session, group_id),
         settings = fetch_settings(workspace["id"]),
         true <- enabled?(settings) || {:error, :personal_meeting_bot_disabled},
         {:ok, resolved_workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace),
         {:ok, bot_name_override} <- Settings.sanitize_bot_name(params["bot_name"]) do
      locale = user_locale(user)

      join_params = %{
        "meet_url" => to_string(params["meet_url"] || "") |> String.trim(),
        "title" => trim_opt(params["title"]),
        "bot_name" => resolve_bot_name(settings, user, bot_name_override),
        "caption_language" => resolve_caption_language(params["caption_language"], settings),
        "retain_audio" => retain_audio?(settings),
        "conversation_id" => trim_opt(params["conversation_id"]),
        "client_request_id" => trim_opt(params["client_request_id"]),
        "language" => locale,
        "origin" => "direct_ui",
        "max_concurrency" => max_concurrency(),
        "max_duration_seconds" => max_duration_seconds()
      }

      Comma.Salix.Client.impl().join_personal_meeting(resolved_workspace, user, join_params)
    end
  end

  def join(_user, _session, _group_id, _params), do: {:error, :invalid_personal_meeting_request}

  @doc "Ask a personal meeting bot owned by this personal Workspace to leave."
  @spec leave(map(), map(), String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def leave(user, session, group_id, meeting_id)
      when is_binary(meeting_id) and meeting_id != "" do
    with {:ok, workspace} <- authorize_personal_group(user, session, group_id),
         {:ok, resolved_workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace) do
      Comma.Salix.Client.impl().leave_personal_meeting(
        resolved_workspace,
        String.trim(meeting_id)
      )
    end
  end

  def leave(_user, _session, _group_id, _meeting_id), do: {:error, :invalid_meeting_id}

  @doc "List personal cloud bot meetings for an authorized personal Workspace."
  @spec list(map(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def list(user, session, group_id, opts \\ []) do
    with {:ok, workspace} <- authorize_personal_group(user, session, group_id),
         {:ok, resolved_workspace} <- Comma.Salix.Client.impl().resolve_workspace_scope(workspace) do
      limit =
        opts
        |> Keyword.get(:limit, @max_list_limit)
        |> max(1)
        |> min(@max_list_limit)

      status = Keyword.get(opts, :status, "all")

      Comma.Salix.Client.impl().list_personal_meetings(resolved_workspace,
        limit: limit,
        status: status
      )
    end
  end

  @doc """
  Resolve effective personal meeting bot settings for an exact Salix Group and user.
  Used by Router-triggered `meeting.join` through `CommaWeb.PersonalMeetingPort`.
  Returns `:none` when the Group is not a registered personal Workspace.
  """
  @spec lookup_for_group(String.t(), String.t() | nil) ::
          {:ok, map()} | :none | {:error, :unavailable}
  def lookup_for_group(group_id, user_id \\ nil) when is_binary(group_id) do
    case Workspaces.get_by_group(group_id) do
      {:ok, %{"kind" => kind} = workspace} when kind not in ["guest", "team"] ->
        owner_id = user_id || workspace["owner_user_id"]
        user = load_user(owner_id)

        if user["kind"] == "guest" do
          :none
        else
          settings = fetch_settings(workspace["id"])

          {:ok,
           %{
             "workspace_id" => workspace["id"],
             "owner_user_id" => workspace["owner_user_id"],
             "router_agent_id" => workspace["router_agent_id"],
             "enabled" => enabled?(settings),
             "bot_name" => resolve_bot_name(settings, user, nil),
             "caption_language" => if(settings, do: settings.caption_language, else: "auto"),
             "retain_audio" => retain_audio?(settings),
             "prefer_local_when_desktop_active" =>
               if(settings, do: settings.prefer_local_when_desktop_active, else: true),
             "max_concurrency" => max_concurrency(),
             "max_duration_seconds" => max_duration_seconds()
           }}
        end

      {:ok, _non_personal} ->
        :none

      {:error, :not_found} ->
        :none
    end
  rescue
    exception ->
      Logger.warning(
        "personal_meetings_lookup_exception group=#{group_id} error=#{Exception.message(exception)}"
      )

      {:error, :unavailable}
  end

  @doc "Resolve the displayed Bot name: request override > saved setting > user-based default."
  @spec resolve_bot_name(Settings.t() | nil, map(), String.t() | nil) :: String.t()
  def resolve_bot_name(settings, user, override \\ nil) do
    cond do
      is_binary(override) and String.trim(override) != "" ->
        String.trim(override)

      not is_nil(settings) and is_binary(settings.bot_name) and
          String.trim(settings.bot_name) != "" ->
        String.trim(settings.bot_name)

      true ->
        default_bot_name(user)
    end
  end

  @spec default_bot_name(map()) :: String.t()
  def default_bot_name(user) when is_map(user) do
    locale = user_locale(user)
    name = trim_opt(user["name"] || user[:name])

    case {locale, name} do
      {"zh-CN", n} when is_binary(n) -> truncate("#{n} 的 Comma", Settings.max_bot_name_length())
      {"zh-CN", nil} -> "Comma 会议助理"
      {_, n} when is_binary(n) -> truncate("#{n}'s Comma", Settings.max_bot_name_length())
      {_, nil} -> "Comma Notetaker"
    end
  end

  def default_bot_name(_user), do: "Comma Notetaker"

  defp authorize_personal_group(user, session, group_id) do
    cond do
      user["kind"] == "guest" ->
        {:error, :guest_workspace_not_supported}

      true ->
        case Workspaces.authorize_group(user, session, group_id) do
          {:ok, %{"kind" => "guest"}} -> {:error, :guest_workspace_not_supported}
          {:ok, %{"kind" => "team"}} -> {:error, :team_workspace_not_supported}
          {:ok, workspace} -> {:ok, workspace}
          {:error, _} = error -> error
        end
    end
  end

  defp fetch_settings(workspace_id) when is_binary(workspace_id),
    do: Repo.get(Settings, workspace_id)

  defp fetch_settings(_), do: nil

  defp enabled?(%Settings{enabled: true}), do: true
  defp enabled?(_), do: false

  defp retain_audio?(%Settings{retain_audio: value}) when is_boolean(value), do: value
  defp retain_audio?(_), do: true

  defp present_settings(workspace, user, settings) do
    %{
      "workspace_id" => workspace["id"],
      "group_id" => workspace["default_group_id"],
      "enabled" => enabled?(settings),
      "bot_name" => settings && settings.bot_name,
      "effective_bot_name" => resolve_bot_name(settings, user, nil),
      "default_bot_name" => default_bot_name(user),
      "caption_language" => (settings && settings.caption_language) || "auto",
      "calendar_autojoin_mode" => (settings && settings.calendar_autojoin_mode) || "off",
      "prefer_local_when_desktop_active" =>
        if(settings, do: settings.prefer_local_when_desktop_active, else: true),
      "retain_audio" => retain_audio?(settings),
      "revision" => (settings && settings.revision) || 0,
      "max_concurrency" => max_concurrency(),
      "max_duration_seconds" => max_duration_seconds()
    }
  end

  defp normalize_update_attrs(attrs) do
    allowed_keys =
      ~w(enabled bot_name caption_language calendar_autojoin_mode prefer_local_when_desktop_active retain_audio revision)

    unknown =
      attrs
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Enum.reject(&(&1 in allowed_keys))

    if unknown != [] do
      {:error, :invalid_personal_meeting_settings}
    else
      with {:ok, enabled_opt} <- parse_optional_bool(attrs, "enabled"),
           {:ok, bot_name_opt} <- parse_optional_bot_name(attrs),
           {:ok, caption_opt} <-
             parse_optional_enum(attrs, "caption_language", Settings.caption_languages()),
           {:ok, mode_opt} <-
             parse_optional_enum(
               attrs,
               "calendar_autojoin_mode",
               Settings.calendar_autojoin_modes()
             ),
           {:ok, prefer_local_opt} <-
             parse_optional_bool(attrs, "prefer_local_when_desktop_active"),
           {:ok, retain_audio_opt} <- parse_optional_bool(attrs, "retain_audio"),
           {:ok, expected_revision} <- parse_optional_revision(attrs) do
        map =
          %{}
          |> put_present(:enabled, enabled_opt)
          |> put_present(:bot_name, bot_name_opt)
          |> put_present(:caption_language, caption_opt)
          |> put_present(:calendar_autojoin_mode, mode_opt)
          |> put_present(:prefer_local_when_desktop_active, prefer_local_opt)
          |> put_present(:retain_audio, retain_audio_opt)
          |> put_present(:expected_revision, expected_revision)

        {:ok, map}
      end
    end
  end

  defp parse_optional_bot_name(attrs) do
    case fetch_key(attrs, "bot_name") do
      :absent ->
        {:ok, :absent}

      {:ok, value} ->
        case Settings.sanitize_bot_name(value) do
          {:ok, clean} -> {:ok, {:ok, clean}}
          {:error, :invalid_bot_name} -> {:error, :invalid_personal_meeting_settings}
        end
    end
  end

  defp parse_optional_enum(attrs, key, allowed) do
    case fetch_key(attrs, key) do
      :absent ->
        {:ok, :absent}

      {:ok, value} when is_binary(value) ->
        if value in allowed,
          do: {:ok, {:ok, value}},
          else: {:error, :invalid_personal_meeting_settings}

      _ ->
        {:error, :invalid_personal_meeting_settings}
    end
  end

  defp parse_optional_bool(attrs, key) do
    case fetch_key(attrs, key) do
      :absent -> {:ok, :absent}
      {:ok, value} when is_boolean(value) -> {:ok, {:ok, value}}
      _ -> {:error, :invalid_personal_meeting_settings}
    end
  end

  defp parse_optional_revision(attrs) do
    case fetch_key(attrs, "revision") do
      :absent -> {:ok, :absent}
      {:ok, nil} -> {:ok, :absent}
      {:ok, value} when is_integer(value) and value >= 0 -> {:ok, {:ok, value}}
      _ -> {:error, :invalid_personal_meeting_settings}
    end
  end

  defp fetch_key(map, key) do
    atom_key = String.to_existing_atom(key)

    cond do
      Map.has_key?(map, key) -> {:ok, Map.get(map, key)}
      Map.has_key?(map, atom_key) -> {:ok, Map.get(map, atom_key)}
      true -> :absent
    end
  rescue
    ArgumentError ->
      if Map.has_key?(map, key), do: {:ok, Map.get(map, key)}, else: :absent
  end

  defp put_present(map, _key, :absent), do: map
  defp put_present(map, key, {:ok, value}), do: Map.put(map, key, value)

  defp resolve_caption_language(override, settings) do
    cond do
      is_binary(override) and override in Settings.caption_languages() ->
        override

      not is_nil(settings) and settings.caption_language in Settings.caption_languages() ->
        settings.caption_language

      true ->
        "auto"
    end
  end

  defp load_user(user_id) when is_binary(user_id) and user_id != "" do
    case Repo.get(User, user_id) do
      %User{} = u ->
        %{"id" => u.id, "name" => u.name, "locale" => u.locale, "kind" => u.kind}

      nil ->
        %{}
    end
  end

  defp load_user(_), do: %{}

  defp user_locale(user) when is_map(user) do
    locale = user["locale"] || user[:locale]
    if locale in Accounts.User.locales(), do: locale, else: "en"
  end

  defp user_locale(_), do: "en"

  defp trim_opt(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim_opt(_), do: nil

  defp truncate(str, max) do
    if String.length(str) <= max, do: str, else: String.slice(str, 0, max)
  end
end
