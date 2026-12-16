defmodule BridgeForTeams.MemberImPolicy do
  @moduledoc """
  Organization-level switches for member personal IM connections and sends:

    * `require_directory_email_match` (default `false`): when `true`, disables
      browser OAuth fallback when the Feishu/Lark Contacts directory cannot
      match a member's email (fail closed).
    * `personal_im_attribution_suffix` (default `false`): when `true`, forces
      the "经 Comma 发送" / "Sent via Comma" attribution suffix on personal IM
      messages sent by members of the organization.

  Active organization `owner` and `admin` members may read and update these
  switches. Updates lock the organization row and write an immutable audit row
  (`org.member_im_policy.updated`); no-op updates write nothing; refused writes
  record a denied audit row.
  """

  import Ecto.Query

  alias BridgeForTeams.{Observability, OrgCommaAccounts, Repo}
  alias BridgeForTeams.Schema.{Organization, OrgMembership, User}

  @controllable_capabilities ~w(
    calendar
    directory_read
    docs_read
    docs_write
    im_read
    im_speak
    meetings_read
    routine
    tables_read
  )

  @type policy :: %{
          require_directory_email_match: boolean(),
          personal_im_attribution_suffix: boolean(),
          disabled_personal_im_capabilities: [String.t()],
          standing_memory_enabled: boolean()
        }

  @default_policy %{
    require_directory_email_match: false,
    personal_im_attribution_suffix: false,
    disabled_personal_im_capabilities: [],
    standing_memory_enabled: true
  }

  @doc "Ordered list of controllable personal IM capability packs (aligned with `ScopeCatalog.capabilities/0`)."
  @spec controllable_capabilities() :: [String.t()]
  def controllable_capabilities, do: @controllable_capabilities

  @doc "The organization's member IM policy switches."
  @spec policy(Organization.t()) :: policy()
  def policy(%Organization{} = org) do
    %{
      require_directory_email_match: org.require_directory_email_match == true,
      personal_im_attribution_suffix: org.personal_im_attribution_suffix == true,
      disabled_personal_im_capabilities:
        normalize_stored_capabilities(org.disabled_personal_im_capabilities),
      standing_memory_enabled: org.standing_memory_enabled != false
    }
  end

  @doc "Reads the member IM policy for `org_id`."
  @spec for_org(Ecto.UUID.t() | nil) :: {:ok, policy()} | {:error, :invalid_org_id | :not_found}
  def for_org(org_id) when is_binary(org_id) do
    case Ecto.UUID.cast(org_id) do
      {:ok, uuid} ->
        case Repo.one(
               from(o in Organization,
                 where: o.id == ^uuid,
                 select:
                   {o.require_directory_email_match, o.personal_im_attribution_suffix,
                    o.disabled_personal_im_capabilities, o.standing_memory_enabled}
               )
             ) do
          {require_match, force_suffix, disabled_caps, standing_memory_enabled} ->
            {:ok,
             %{
               require_directory_email_match: require_match == true,
               personal_im_attribution_suffix: force_suffix == true,
               disabled_personal_im_capabilities: normalize_stored_capabilities(disabled_caps),
               standing_memory_enabled: standing_memory_enabled != false
             }}

          nil ->
            {:error, :not_found}
        end

      :error ->
        {:error, :invalid_org_id}
    end
  end

  def for_org(_org_id), do: {:error, :invalid_org_id}

  @doc "Default policy when no organization is attached."
  @spec default_policy() :: policy()
  def default_policy, do: @default_policy

  @doc """
  Updates `require_directory_email_match` and/or `personal_im_attribution_suffix`
  as `opts[:actor_user_id]` (must be an active `owner` or `admin` of the active
  organization). Writes an `org.member_im_policy.updated` audit entry on change
  or refusal.
  """
  @spec set(Organization.t(), map(), keyword()) ::
          {:ok, policy()}
          | {:error, :invalid_policy | :forbidden | :org_not_found | term()}
  def set(%Organization{} = org, attrs, opts) when is_map(attrs) do
    actor_user_id = Keyword.get(opts, :actor_user_id)

    with {:ok, requested} <- parse_attrs(attrs) do
      result =
        Repo.transaction(fn ->
          with :ok <- OrgCommaAccounts.lock_org(org.id),
               :ok <- admin_or_owner(org.id, actor_user_id),
               %Organization{} = current <- Repo.get(Organization, org.id) do
            before = policy(current)

            next = %{
              require_directory_email_match:
                Map.get(
                  requested,
                  :require_directory_email_match,
                  before.require_directory_email_match
                ),
              personal_im_attribution_suffix:
                Map.get(
                  requested,
                  :personal_im_attribution_suffix,
                  before.personal_im_attribution_suffix
                ),
              disabled_personal_im_capabilities:
                Map.get(
                  requested,
                  :disabled_personal_im_capabilities,
                  before.disabled_personal_im_capabilities
                ),
              standing_memory_enabled:
                Map.get(
                  requested,
                  :standing_memory_enabled,
                  before.standing_memory_enabled
                )
            }

            if before == next do
              before
            else
              with {:ok, updated} <-
                     current
                     |> Organization.member_im_policy_changeset(next)
                     |> Repo.update(),
                   {:ok, _audit} <- audit_updated(updated, actor_user_id, before, next, opts) do
                policy(updated)
              else
                {:error, reason} -> Repo.rollback(reason)
              end
            end
          else
            nil -> Repo.rollback(:org_not_found)
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

      case result do
        {:error, :forbidden} ->
          _ = audit_denied(org, actor_user_id, opts)
          {:error, :forbidden}

        other ->
          other
      end
    end
  end

  def set(%Organization{}, _attrs, _opts), do: {:error, :invalid_policy}

  defp parse_attrs(attrs) do
    has_match? =
      Map.has_key?(attrs, :require_directory_email_match) or
        Map.has_key?(attrs, "require_directory_email_match")

    has_suffix? =
      Map.has_key?(attrs, :personal_im_attribution_suffix) or
        Map.has_key?(attrs, "personal_im_attribution_suffix")

    has_disabled? =
      Map.has_key?(attrs, :disabled_personal_im_capabilities) or
        Map.has_key?(attrs, "disabled_personal_im_capabilities")

    has_standing_memory? =
      Map.has_key?(attrs, :standing_memory_enabled) or
        Map.has_key?(attrs, "standing_memory_enabled")

    if not has_match? and not has_suffix? and not has_disabled? and not has_standing_memory? do
      {:error, :invalid_policy}
    else
      with {:ok, map1} <-
             maybe_put_bool(
               %{},
               attrs,
               :require_directory_email_match,
               "require_directory_email_match",
               has_match?
             ),
           {:ok, map2} <-
             maybe_put_bool(
               map1,
               attrs,
               :personal_im_attribution_suffix,
               "personal_im_attribution_suffix",
               has_suffix?
             ),
           {:ok, map3} <- maybe_put_disabled_capabilities(map2, attrs, has_disabled?),
           {:ok, map4} <-
             maybe_put_bool(
               map3,
               attrs,
               :standing_memory_enabled,
               "standing_memory_enabled",
               has_standing_memory?
             ) do
        {:ok, map4}
      end
    end
  end

  defp maybe_put_disabled_capabilities(acc, _attrs, false), do: {:ok, acc}

  defp maybe_put_disabled_capabilities(acc, attrs, true) do
    raw =
      if Map.has_key?(attrs, :disabled_personal_im_capabilities),
        do: Map.get(attrs, :disabled_personal_im_capabilities),
        else: Map.get(attrs, "disabled_personal_im_capabilities")

    if is_list(raw) and Enum.all?(raw, &is_binary/1) do
      trimmed = Enum.map(raw, &String.trim/1)

      if Enum.all?(trimmed, &(&1 in @controllable_capabilities)) do
        {:ok,
         Map.put(acc, :disabled_personal_im_capabilities, trimmed |> Enum.uniq() |> Enum.sort())}
      else
        {:error, :invalid_policy}
      end
    else
      {:error, :invalid_policy}
    end
  end

  defp normalize_stored_capabilities(list) when is_list(list) do
    list
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(&1 in @controllable_capabilities))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp normalize_stored_capabilities(_other), do: []

  defp maybe_put_bool(acc, _attrs, _atom_key, _str_key, false), do: {:ok, acc}

  defp maybe_put_bool(acc, attrs, atom_key, str_key, true) do
    val =
      if Map.has_key?(attrs, atom_key),
        do: Map.get(attrs, atom_key),
        else: Map.get(attrs, str_key)

    if is_boolean(val), do: {:ok, Map.put(acc, atom_key, val)}, else: {:error, :invalid_policy}
  end

  defp admin_or_owner(org_id, actor_user_id) when is_binary(actor_user_id) do
    from(m in OrgMembership,
      join: o in Organization,
      on: o.id == m.org_id,
      join: u in User,
      on: u.id == m.user_id,
      where:
        m.org_id == ^org_id and m.user_id == ^actor_user_id and m.role in ["owner", "admin"] and
          o.status == "active" and u.status == "active",
      select: true
    )
    |> Repo.exists?()
    |> if(do: :ok, else: {:error, :forbidden})
  end

  defp admin_or_owner(_org_id, _actor_user_id), do: {:error, :forbidden}

  defp audit_updated(org, actor_user_id, before, next, opts) do
    Observability.record_audit(%{
      org_id: org.id,
      actor_type: if(actor_user_id, do: "user", else: "system"),
      actor_user_id: actor_user_id,
      actor_label: Keyword.get(opts, :actor_label),
      action: "org.member_im_policy.updated",
      resource_type: "organization",
      resource_id: org.id,
      resource_label: org.name,
      result: "ok",
      request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
      metadata: %{
        "before" => %{
          "require_directory_email_match" => before.require_directory_email_match,
          "personal_im_attribution_suffix" => before.personal_im_attribution_suffix,
          "disabled_personal_im_capabilities" => before.disabled_personal_im_capabilities,
          "standing_memory_enabled" => before.standing_memory_enabled
        },
        "after" => %{
          "require_directory_email_match" => next.require_directory_email_match,
          "personal_im_attribution_suffix" => next.personal_im_attribution_suffix,
          "disabled_personal_im_capabilities" => next.disabled_personal_im_capabilities,
          "standing_memory_enabled" => next.standing_memory_enabled
        }
      }
    })
  end

  defp audit_denied(org, actor_user_id, opts) do
    Observability.record_audit(%{
      org_id: org.id,
      actor_type: if(actor_user_id, do: "user", else: "system"),
      actor_user_id: actor_user_id,
      actor_label: Keyword.get(opts, :actor_label),
      action: "org.member_im_policy.updated",
      resource_type: "organization",
      resource_id: org.id,
      resource_label: org.name,
      result: "denied",
      reason_class: "forbidden",
      request_id: Keyword.get(opts, :request_id, SystemsRuntime.Proc.uuid()),
      metadata: %{}
    })
  end
end
