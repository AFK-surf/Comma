defmodule Comma.PersonalIM do
  @moduledoc """
  Sole-owner Workspace settings for personal IM sending (3A attribution suffix
  and 1A trusted target allowlist) and append-only immutable send audit logs.

  All user-facing reads and writes require that the caller is the sole active
  owner of the Workspace (`Comma.Workspaces.sole_owner_user_id(group_id)`).
  Multi-member Workspaces and non-owners are always refused.
  """

  import Ecto.Query

  alias Comma.Data.{PersonalIMSendAudit, Workspace}
  alias Comma.Ports.CftBridge
  alias Comma.{Repo, Workspaces}

  @providers ~w(feishu lark slack)
  @target_types ~w(chat_id open_id)
  @locales ~w(zh_Hans en)
  @max_trusted_targets 50
  @max_label_chars 200
  @default_audit_limit 50
  @max_audit_limit 200

  @doc "Attribution suffix text for the given locale."
  @spec attribution_text(String.t() | nil) :: String.t()
  def attribution_text("en"), do: "Sent via Comma"
  def attribution_text(_locale), do: "经 Comma 发送"

  @doc """
  Computes the lowercase hex SHA-256 digest over the canonical compact UTF-8
  JSON encoding (no insignificant whitespace) of the send specification using
  the fixed 9-key order:

  1. `"provider"` (`String.t()`)
  2. `"sender_open_id"` (`String.t() | nil`)
  3. `"target_type"` (`String.t()`)
  4. `"target_id"` (`String.t()`)
  5. `"reply_to_message_id"` (`String.t() | nil`)
  6. `"reply_in_thread"` (`boolean()`)
  7. `"text"` (`String.t()`)
  8. `"attribution_applied"` (`boolean()`)
  9. `"attribution_text"` (`String.t() | nil`)

  Clients recompute this digest locally before submitting card approval.
  """
  @spec content_sha256(map()) :: String.t()
  def content_sha256(spec) when is_map(spec) do
    canonical =
      Jason.OrderedObject.new([
        {"provider", str_field(spec, "provider", :provider)},
        {"sender_open_id", opt_str_field(spec, "sender_open_id", :sender_open_id)},
        {"target_type", str_field(spec, "target_type", :target_type)},
        {"target_id", str_field(spec, "target_id", :target_id)},
        {"reply_to_message_id", opt_str_field(spec, "reply_to_message_id", :reply_to_message_id)},
        {"reply_in_thread", bool_field(spec, "reply_in_thread", :reply_in_thread)},
        {"text", str_field(spec, "text", :text)},
        {"attribution_applied", bool_field(spec, "attribution_applied", :attribution_applied)},
        {"attribution_text", opt_str_field(spec, "attribution_text", :attribution_text)}
      ])
      |> Jason.encode!()

    :crypto.hash(:sha256, canonical) |> Base.encode16(case: :lower)
  end

  @doc """
  Fetches the live organization member IM policy for a Team Workspace, failing
  closed (`{:error, :org_policy_unavailable}`) if the BFT bridge returns an
  error. Personal Workspaces always return the default policy.
  """
  @spec fetch_org_policy(String.t() | nil, String.t() | nil) ::
          {:ok,
           %{
             require_directory_email_match: boolean(),
             personal_im_attribution_suffix: boolean(),
             disabled_personal_im_capabilities: [String.t()],
             standing_memory_enabled: boolean()
           }}
          | {:error, :org_policy_unavailable}
  def fetch_org_policy("team", org_id) when is_binary(org_id) and org_id != "" do
    case CftBridge.member_im_policy(org_id) do
      {:ok, %{} = policy} ->
        {:ok,
         %{
           require_directory_email_match: policy[:require_directory_email_match] == true,
           personal_im_attribution_suffix: policy[:personal_im_attribution_suffix] == true,
           disabled_personal_im_capabilities:
             policy |> Map.get(:disabled_personal_im_capabilities, []) |> List.wrap(),
           standing_memory_enabled: Map.get(policy, :standing_memory_enabled, true) != false
         }}

      {:error, _reason} ->
        {:error, :org_policy_unavailable}
    end
  end

  def fetch_org_policy(_kind, _org_id) do
    {:ok,
     %{
       require_directory_email_match: false,
       personal_im_attribution_suffix: false,
       disabled_personal_im_capabilities: [],
       standing_memory_enabled: true
     }}
  end

  @doc """
  Strict variant of `get_settings/1` for send paths: fails closed with
  `{:error, :org_policy_unavailable}` if the organization policy cannot be read.
  """
  @spec get_settings_strict(Workspace.t() | map()) ::
          {:ok, map()} | {:error, :org_policy_unavailable}
  def get_settings_strict(%Workspace{} = workspace) do
    with {:ok, org_policy} <- fetch_org_policy(workspace.kind, workspace.org_id) do
      {:ok, build_settings_view_with_policy(workspace.personal_im_settings || %{}, org_policy)}
    end
  end

  def get_settings_strict(%{} = workspace) do
    raw = workspace["personal_im_settings"] || workspace[:personal_im_settings] || %{}
    kind = workspace["kind"] || workspace[:kind]
    org_id = workspace["org_id"] || workspace[:org_id]

    with {:ok, org_policy} <- fetch_org_policy(kind, org_id) do
      {:ok, build_settings_view_with_policy(raw, org_policy)}
    end
  end

  @doc """
  Returns the effective personal IM settings for a Workspace struct or map,
  overlaying the live organization-level 3A attribution policy when the
  Workspace belongs to an organization.
  """
  @spec get_settings(Workspace.t() | map()) :: map()
  def get_settings(%Workspace{} = workspace) do
    build_settings_view(workspace.personal_im_settings || %{}, workspace.kind, workspace.org_id)
  end

  def get_settings(%{} = workspace) do
    raw = workspace["personal_im_settings"] || workspace[:personal_im_settings] || %{}
    kind = workspace["kind"] || workspace[:kind]
    org_id = workspace["org_id"] || workspace[:org_id]
    build_settings_view(raw, kind, org_id)
  end

  @doc "Authorizes sole-owner Team Workspace access to `group_id` and returns effective personal IM settings."
  @spec get_settings_for_group(map(), map(), String.t()) ::
          {:ok, map()} | {:error, :forbidden | :not_found | term()}
  def get_settings_for_group(user, session, group_id) do
    with {:ok, workspace} <- authorize_team_sole_owner(user, session, group_id) do
      {:ok, get_settings(workspace)}
    end
  end

  @doc """
  Updates the sole owner's personal IM settings (`attribution_suffix_enabled`,
  `attribution_locale`, `trusted_targets`) for a Team Workspace `group_id`.
  """
  @spec update_settings(map(), map(), String.t(), map()) ::
          {:ok, map()} | {:error, :forbidden | :not_found | {:bad_request, String.t()} | term()}
  def update_settings(user, session, group_id, attrs) when is_map(attrs) do
    with {:ok, workspace} <- authorize_team_sole_owner(user, session, group_id) do
      Repo.transaction(fn ->
        case Repo.one(from(w in Workspace, where: w.id == ^workspace.id, lock: "FOR UPDATE")) do
          nil ->
            Repo.rollback(:not_found)

          %Workspace{} = locked ->
            with {:ok, next_settings} <-
                   merge_and_validate_settings(locked.personal_im_settings || %{}, attrs),
                 {:ok, updated} <-
                   locked
                   |> Workspace.personal_im_settings_changeset(next_settings)
                   |> Repo.update() do
              get_settings(updated)
            else
              {:error, reason} -> Repo.rollback(reason)
            end
        end
      end)
    end
  end

  def update_settings(_user, _session, _group_id, _attrs),
    do: {:error, {:bad_request, "settings payload must be an object"}}

  @doc """
  Adds a trusted target to the Workspace's allowlist (deduplicated, capped at
  #{@max_trusted_targets} entries).
  """
  @spec add_trusted_target(String.t(), map()) ::
          {:ok, map()} | {:error, :not_found | {:bad_request, String.t()} | term()}
  def add_trusted_target(workspace_id, target)
      when is_binary(workspace_id) and is_map(target) do
    with {:ok, normalized} <- validate_target(target) do
      Repo.transaction(fn ->
        case Repo.one(from(w in Workspace, where: w.id == ^workspace_id, lock: "FOR UPDATE")) do
          nil ->
            Repo.rollback(:not_found)

          %Workspace{} = workspace ->
            current = normalize_stored_settings(workspace.personal_im_settings || %{})
            existing = current["trusted_targets"]

            deduped =
              Enum.reject(existing, fn entry ->
                entry["provider"] == normalized["provider"] and
                  entry["target_type"] == normalized["target_type"] and
                  entry["target_id"] == normalized["target_id"]
              end)

            if length(deduped) >= @max_trusted_targets do
              Repo.rollback(
                {:bad_request, "trusted_targets limit (#{@max_trusted_targets}) reached"}
              )
            else
              next_settings = Map.put(current, "trusted_targets", [normalized | deduped])

              case workspace
                   |> Workspace.personal_im_settings_changeset(next_settings)
                   |> Repo.update() do
                {:ok, updated} -> get_settings(updated)
                {:error, reason} -> Repo.rollback(reason)
              end
            end
        end
      end)
    end
  end

  def add_trusted_target(_workspace_id, _target),
    do: {:error, {:bad_request, "invalid target"}}

  @doc """
  Atomically removes a single `(provider, target_type, target_id)` entry from
  the sole owner's allowlist under a `FOR UPDATE` row lock.
  """
  @spec remove_trusted_target(map(), map(), String.t(), map()) ::
          {:ok, map()} | {:error, :forbidden | :not_found | {:bad_request, String.t()} | term()}
  def remove_trusted_target(user, session, group_id, params) when is_map(params) do
    provider = params["provider"] || params[:provider]
    target_type = params["target_type"] || params[:target_type]
    target_id = params["target_id"] || params[:target_id]

    cond do
      provider not in @providers ->
        {:error, {:bad_request, "provider must be feishu, lark, or slack"}}

      target_type not in @target_types ->
        {:error, {:bad_request, "target_type must be chat_id or open_id"}}

      not is_binary(target_id) or String.trim(target_id) == "" ->
        {:error, {:bad_request, "target_id must be a non-empty string"}}

      true ->
        clean_id = String.trim(target_id)

        with {:ok, workspace} <- authorize_team_sole_owner(user, session, group_id) do
          Repo.transaction(fn ->
            case Repo.one(from(w in Workspace, where: w.id == ^workspace.id, lock: "FOR UPDATE")) do
              nil ->
                Repo.rollback(:not_found)

              %Workspace{} = locked ->
                current = normalize_stored_settings(locked.personal_im_settings || %{})

                remaining =
                  Enum.reject(current["trusted_targets"], fn entry ->
                    entry["provider"] == provider and
                      entry["target_type"] == target_type and
                      entry["target_id"] == clean_id
                  end)

                next_settings = Map.put(current, "trusted_targets", remaining)

                case locked
                     |> Workspace.personal_im_settings_changeset(next_settings)
                     |> Repo.update() do
                  {:ok, updated} -> get_settings(updated)
                  {:error, reason} -> Repo.rollback(reason)
                end
            end
          end)
        end
    end
  end

  def remove_trusted_target(_user, _session, _group_id, _params),
    do: {:error, {:bad_request, "invalid target"}}

  @doc "Checks whether `(provider, target_type, target_id)` is in the Workspace's allowlist."
  @spec trusted_target?(Workspace.t() | map(), String.t(), String.t(), String.t()) :: boolean()
  def trusted_target?(workspace, provider, target_type, target_id)
      when is_binary(provider) and is_binary(target_type) and is_binary(target_id) do
    raw =
      case workspace do
        %Workspace{personal_im_settings: map} -> map || %{}
        %{} = map -> map["personal_im_settings"] || map[:personal_im_settings] || %{}
        _ -> %{}
      end

    raw
    |> normalize_stored_settings()
    |> Map.get("trusted_targets", [])
    |> Enum.any?(fn entry ->
      entry["provider"] == provider and
        entry["target_type"] == target_type and
        entry["target_id"] == target_id
    end)
  end

  def trusted_target?(_workspace, _provider, _target_type, _target_id), do: false

  @doc """
  Inserts an append-only immutable send audit record. Never updates or deletes.
  """
  @spec record_send_audit(map()) :: {:ok, PersonalIMSendAudit.t()} | {:error, Ecto.Changeset.t()}
  def record_send_audit(attrs) when is_map(attrs) do
    attrs
    |> PersonalIMSendAudit.insert_changeset()
    |> Repo.insert()
  end

  @doc """
  Lists immutable personal IM send audit records for `group_id` (newest first),
  strictly for the Workspace's sole active owner.
  """
  @spec list_send_audits(map(), map(), String.t(), keyword()) ::
          {:ok, [map()]} | {:error, :forbidden | :not_found | term()}
  def list_send_audits(user, session, group_id, opts \\ []) do
    with {:ok, _workspace} <- authorize_team_sole_owner(user, session, group_id) do
      limit =
        opts
        |> Keyword.get(:limit, @default_audit_limit)
        |> normalize_limit()

      offset =
        opts
        |> Keyword.get(:offset, 0)
        |> normalize_offset()

      rows =
        from(a in PersonalIMSendAudit,
          where: a.group_id == ^group_id,
          order_by: [desc: a.inserted_at, desc: a.id],
          limit: ^limit,
          offset: ^offset
        )
        |> Repo.all()
        |> Enum.map(&serialize_audit/1)

      {:ok, rows}
    end
  end

  @doc "Authorizes that `user` (with `session`) is the sole active owner of `group_id`."
  @spec authorize_sole_owner(map(), map(), String.t()) ::
          {:ok, Workspace.t()} | {:error, :forbidden | :not_found | term()}
  def authorize_sole_owner(user, session, group_id)
      when is_map(user) and is_map(session) and is_binary(group_id) and group_id != "" do
    user_id = user["id"]

    with %Workspace{} = workspace <- Repo.get_by(Workspace, salix_group_id: group_id),
         {:ok, _authorized} <- Workspaces.authorize(user, session, workspace.id) do
      case Workspaces.sole_owner_user_id(group_id) do
        {:ok, ^user_id} -> {:ok, workspace}
        _ -> {:error, :forbidden}
      end
    else
      nil -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  def authorize_sole_owner(_user, _session, _group_id), do: {:error, :forbidden}

  defp authorize_team_sole_owner(user, session, group_id) do
    with {:ok, %Workspace{kind: "team"} = workspace} <-
           authorize_sole_owner(user, session, group_id) do
      {:ok, workspace}
    else
      {:ok, %Workspace{}} -> {:error, :forbidden}
      {:error, _} = err -> err
    end
  end

  defp build_settings_view(raw, kind, org_id) do
    case fetch_org_policy(kind, org_id) do
      {:ok, policy} ->
        build_settings_view_with_policy(raw, policy, false)

      {:error, _} ->
        # Fail closed to match send-path enforcement when org policy is temporarily unreachable.
        build_settings_view_with_policy(
          raw,
          %{require_directory_email_match: true, personal_im_attribution_suffix: true},
          true
        )
    end
  end

  defp build_settings_view_with_policy(raw, org_policy, org_policy_unavailable? \\ false) do
    stored = normalize_stored_settings(raw)
    org_forced? = org_policy.personal_im_attribution_suffix == true
    personal_enabled? = stored["attribution_suffix_enabled"] == true

    %{
      "attribution_suffix_enabled" => personal_enabled?,
      "org_attribution_suffix_forced" => org_forced?,
      "org_policy_unavailable" => org_policy_unavailable?,
      "effective_attribution_suffix" => org_forced? or personal_enabled?,
      "attribution_locale" => stored["attribution_locale"],
      "trusted_targets" => stored["trusted_targets"]
    }
  end

  defp normalize_stored_settings(raw) when is_map(raw) do
    locale =
      case raw["attribution_locale"] do
        loc when loc in @locales -> loc
        _ -> "zh_Hans"
      end

    targets =
      raw["trusted_targets"]
      |> List.wrap()
      |> Enum.filter(&is_map/1)
      |> Enum.take(@max_trusted_targets)

    %{
      "attribution_suffix_enabled" => raw["attribution_suffix_enabled"] == true,
      "attribution_locale" => locale,
      "trusted_targets" => targets
    }
  end

  defp normalize_stored_settings(_raw) do
    %{
      "attribution_suffix_enabled" => false,
      "attribution_locale" => "zh_Hans",
      "trusted_targets" => []
    }
  end

  defp merge_and_validate_settings(current_raw, attrs) do
    current = normalize_stored_settings(current_raw)

    with {:ok, suffix_enabled} <-
           validate_optional_bool(
             attrs,
             "attribution_suffix_enabled",
             current["attribution_suffix_enabled"]
           ),
         {:ok, locale} <-
           validate_optional_locale(attrs, "attribution_locale", current["attribution_locale"]),
         {:ok, targets} <-
           validate_optional_targets(attrs, "trusted_targets", current["trusted_targets"]) do
      {:ok,
       %{
         "attribution_suffix_enabled" => suffix_enabled,
         "attribution_locale" => locale,
         "trusted_targets" => targets
       }}
    end
  end

  defp validate_optional_bool(attrs, key, default) do
    case Map.fetch(attrs, key) do
      :error -> {:ok, default}
      {:ok, val} when is_boolean(val) -> {:ok, val}
      {:ok, _other} -> {:error, {:bad_request, "#{key} must be a boolean"}}
    end
  end

  defp validate_optional_locale(attrs, key, default) do
    case Map.fetch(attrs, key) do
      :error ->
        {:ok, default}

      {:ok, val} when val in @locales ->
        {:ok, val}

      {:ok, _other} ->
        {:error, {:bad_request, "#{key} must be one of #{Enum.join(@locales, ", ")}"}}
    end
  end

  defp validate_optional_targets(attrs, key, default) do
    case Map.fetch(attrs, key) do
      :error ->
        {:ok, default}

      {:ok, list} when is_list(list) ->
        with {:ok, validated} <- validate_target_list(list) do
          deduped =
            validated
            |> Enum.uniq_by(&{&1["provider"], &1["target_type"], &1["target_id"]})

          if length(deduped) > @max_trusted_targets do
            {:error, {:bad_request, "trusted_targets exceeds limit of #{@max_trusted_targets}"}}
          else
            {:ok, deduped}
          end
        end

      {:ok, _other} ->
        {:error, {:bad_request, "#{key} must be a list"}}
    end
  end

  defp validate_target_list(list) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, acc} ->
      case validate_target(item) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      err -> err
    end
  end

  defp validate_target(target) when is_map(target) do
    provider = target["provider"] || target[:provider]
    target_type = target["target_type"] || target[:target_type]
    target_id = target["target_id"] || target[:target_id]
    label = target["label"] || target[:label]
    added_at = target["added_at"] || target[:added_at]

    cond do
      provider not in @providers ->
        {:error, {:bad_request, "trusted_targets.provider must be feishu, lark, or slack"}}

      target_type not in @target_types ->
        {:error, {:bad_request, "trusted_targets.target_type must be chat_id or open_id"}}

      not is_binary(target_id) or String.trim(target_id) == "" ->
        {:error, {:bad_request, "trusted_targets.target_id must be a non-empty string"}}

      not is_nil(label) and not is_binary(label) ->
        {:error, {:bad_request, "trusted_targets.label must be a string"}}

      true ->
        clean_label =
          case label do
            str when is_binary(str) -> str |> String.trim() |> String.slice(0, @max_label_chars)
            _ -> ""
          end

        timestamp =
          if is_binary(added_at) and String.trim(added_at) != "",
            do: String.trim(added_at),
            else: SystemsClock.utc_now() |> DateTime.to_iso8601()

        {:ok,
         %{
           "provider" => provider,
           "target_type" => target_type,
           "target_id" => String.trim(target_id),
           "label" => clean_label,
           "added_at" => timestamp
         }}
    end
  end

  defp validate_target(_other),
    do: {:error, {:bad_request, "each trusted_targets entry must be an object"}}

  defp serialize_audit(%PersonalIMSendAudit{} = row) do
    %{
      "id" => row.id,
      "tenant_id" => row.tenant_id,
      "workspace_id" => row.workspace_id,
      "group_id" => row.group_id,
      "org_id" => row.org_id,
      "actor_user_id" => row.actor_user_id,
      "sender_open_id" => row.sender_open_id,
      "provider" => row.provider,
      "target_type" => row.target_type,
      "target_id" => row.target_id,
      "reply_to_message_id" => row.reply_to_message_id,
      "content_sha256" => row.content_sha256,
      "attribution_applied" => row.attribution_applied,
      "approval_mode" => row.approval_mode,
      "request_id" => row.request_id,
      "status" => row.status,
      "provider_message_id" => row.provider_message_id,
      "error_code" => row.error_code,
      "inserted_at" => DateTime.to_iso8601(row.inserted_at)
    }
  end

  defp normalize_limit(val) when is_integer(val) and val > 0, do: min(val, @max_audit_limit)

  defp normalize_limit(val) when is_binary(val) do
    case Integer.parse(val) do
      {n, ""} when n > 0 -> min(n, @max_audit_limit)
      _ -> @default_audit_limit
    end
  end

  defp normalize_limit(_), do: @default_audit_limit

  defp normalize_offset(val) when is_integer(val) and val >= 0, do: val

  defp normalize_offset(val) when is_binary(val) do
    case Integer.parse(val) do
      {n, ""} when n >= 0 -> n
      _ -> 0
    end
  end

  defp normalize_offset(_), do: 0

  defp str_field(map, str_key, atom_key) do
    case Map.get(map, str_key, Map.get(map, atom_key)) do
      nil -> ""
      val -> to_string(val)
    end
  end

  defp opt_str_field(map, str_key, atom_key) do
    case Map.get(map, str_key, Map.get(map, atom_key)) do
      val when is_binary(val) ->
        case String.trim(val) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  defp bool_field(map, str_key, atom_key) do
    Map.get(map, str_key, Map.get(map, atom_key)) == true
  end
end
