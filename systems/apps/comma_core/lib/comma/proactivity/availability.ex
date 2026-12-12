defmodule Comma.Proactivity.Availability do
  @moduledoc """
  The Proactivity feature flag: whether a User has Proactivity, the desktop
  suggestions that act on what the person is doing (lane F proactive files,
  lanes T and R proposals). It is off by default.

  - `comma.proactivity_enabled` (`:comma_core, :proactivity_enabled`) turns
    it on for every User.
  - `comma.proactivity_user_ids` (`:comma_core, :proactivity_user_ids`)
    turns it on for these Comma User ids only.
  - `comma.proactivity_lane_f_enabled` (`:comma_core, :proactivity_lane_f_enabled`):
    when explicitly `false`, disables server-side Lane F `file-decide` ranking
    (HTTP 403 `proactivity_unavailable`, 0 model calls and 0 metering). Desktop
    local T0-A exact filename matching remains governed by the master
    `proactivity_enabled` flag (`/v1/comma/workspaces` exposes only the master flag).
  - `comma.proactivity_lane_tr_enabled` (`:comma_core, :proactivity_lane_tr_enabled`):
    when explicitly `false`, rejects every new Lane T/R stage (triggers, evaluation
    admission, arbitration enqueue/proposal, claims, previews, lease renewals,
    model/image dispatch, draft publishing before locked handle commit, and first-time
    Task attachments/creation) without recording `tr_draft_failed`. An already-admitted
    in-flight `SalixAgent.Decide.system_call`, `tasks.attach`, or post-lock draft
    publish may finish, but cannot launch a next stage; already-created Tasks remain
    recoverable and cleanup (`discard`/`dismiss`) stays available.

  Admin overrides take precedence over configuration JSON. Registered Users
  can opt in through Debug unless an admin explicitly disables Proactivity.
  The allowlist still grants access. Lane and artifact switches still apply.

  The server is the authority. `GET /v1/comma/workspaces` tells the clients
  (`proactivity_enabled`), and each `/v1/comma/proactive/*` endpoint of the
  feature refuses a User without it with 403 `proactivity_unavailable`
  (`check/1`) before it validates or uses the request. The flag only hides: it deletes no setting, draft or
  record, and the same state shows again when it turns on.
  """

  alias Comma.DesktopFeatureFlags, as: Flags

  @doc "Whether `user` (a public User map, or its id) has Proactivity."
  @spec enabled_for?(map() | String.t() | nil) :: boolean()
  def enabled_for?(user), do: enabled?(Flags.overrides(), user_id(user))

  defp enabled?(flags, id) do
    Flags.enabled_for?(flags, id, :proactivity_enabled, :proactivity_user_ids)
  end

  @doc """
  Whether server-side Lane F `file-decide` ranking is enabled for `user`.
  Setting `comma.proactivity_lane_f_enabled: false` disables server-side
  `file-decide` ranking (HTTP 403, 0 model calls / 0 metering); desktop local
  T0-A exact filename matching remains gated by the master `proactivity_enabled` flag.
  """
  def lane_f_enabled_for?(user) do
    flags = Flags.overrides()
    enabled?(flags, user_id(user)) and Flags.value(flags, :proactivity_lane_f_enabled) != false
  end

  @spec check_lane_f(map() | String.t() | nil) :: :ok | {:error, :proactivity_unavailable}
  def check_lane_f(user),
    do: if(lane_f_enabled_for?(user), do: :ok, else: {:error, :proactivity_unavailable})

  def lane_tr_enabled_for?(user), do: tr?(Flags.overrides(), user_id(user))

  defp tr?(flags, id) do
    enabled?(flags, id) and Flags.value(flags, :proactivity_lane_tr_enabled) != false
  end

  @spec check_lane_tr(map() | String.t() | nil) :: :ok | {:error, :proactivity_unavailable}
  def check_lane_tr(user),
    do: if(lane_tr_enabled_for?(user), do: :ok, else: {:error, :proactivity_unavailable})

  def image_enabled_for?(user),
    do: artifact?(user_id(user), :proactive_image_enabled, :proactive_image_user_ids)

  def image_tenant_pool_allowed?,
    do: Flags.value(Flags.overrides(), :proactive_image_allow_tenant_pool) == true

  def demo_enabled_for?(user),
    do: artifact?(user_id(user), :proactive_demo_enabled, :proactive_demo_user_ids)

  defp artifact?(id, switch, users) do
    flags = Flags.overrides()

    tr?(flags, id) and
      case Flags.value(flags, switch) do
        bool when is_boolean(bool) -> bool
        _ -> id in Flags.value(flags, users)
      end
  end

  @doc """
  `:ok` when `user` has Proactivity, else `{:error, :proactivity_unavailable}`,
  which an endpoint answers with 403 before it validates or uses the request.
  """
  @spec check(map() | String.t() | nil) :: :ok | {:error, :proactivity_unavailable}
  def check(user),
    do: if(enabled_for?(user), do: :ok, else: {:error, :proactivity_unavailable})

  defp user_id(%{"id" => id}), do: id
  defp user_id(id) when is_binary(id), do: id
  defp user_id(_user), do: nil
end
