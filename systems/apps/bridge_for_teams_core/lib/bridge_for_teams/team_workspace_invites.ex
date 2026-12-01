defmodule BridgeForTeams.TeamWorkspaceInvites do
  @moduledoc """
  Invitation email for a pending Team Comma Workspace binding
  (`pending_signup` or `pending_acceptance`).

  A bind or a resend enqueues a `reconcile_outbox` row (op
  `"send_binding_invite"`) in the same transaction as the binding write.
  `BridgeForTeams.Salix.Reconciler` sends it later through
  `BridgeForTeams.TeamWorkspaceInvites.Delivery` (the Comma for Teams Postmark
  server). A failed send never rolls back the binding: a transient failure
  keeps the row pending, a rejected one fails the row.

  The email names the organization and the admin who invited the member, says
  that the team workspace is separate from the member's personal workspace,
  and tells them how to accept in Comma. It is in the member's preferred
  locale, else the org default (`en` or `zh_Hans`).

  Abuse limits (Redis token buckets, `BridgeForTeams.RateLimit`), set by
  `:team_workspace_invite_limits`:

    * per org: `org_burst` emails, refilled to `org_burst` a day;
    * per inviting admin in an org: `actor_burst`, refilled to `actor_burst` an hour;
    * per binding: one email per `resend_cooldown_seconds`.

  A row is sent only while its binding is still pending at the same
  `binding_version`, and only within `@max_age_ms` of the enqueue. A stale or
  expired row settles without email.
  """

  require Logger

  alias BridgeForTeams.{Outbox, RateLimit, Repo}
  alias BridgeForTeams.Schema.{Organization, OrgMemberCommaBinding, User}

  @aggregate "team_workspace_binding"
  @op "send_binding_invite"
  @pending_statuses ~w(pending_signup pending_acceptance)
  @max_age_ms 86_400_000
  @default_limits [org_burst: 200, actor_burst: 50, resend_cooldown_seconds: 600]

  @doc "The outbox op this module owns."
  @spec op() :: String.t()
  def op, do: @op

  @doc "Binding statuses that take an invitation email."
  @spec pending_statuses() :: [String.t()]
  def pending_statuses, do: @pending_statuses

  @doc """
  Consume one invitation from the org and actor buckets. Fails closed when
  Redis is unavailable.
  """
  @spec check_send_limits(Ecto.UUID.t(), Ecto.UUID.t() | nil) ::
          :ok | {:error, :invite_rate_limited | :rate_limiter_unavailable}
  def check_send_limits(org_id, actor_user_id) when is_binary(org_id) do
    org_burst = limit(:org_burst)
    actor_burst = limit(:actor_burst)

    with :ok <- hit({:team_ws_invite_org, org_id}, org_burst, org_burst / 86_400) do
      if is_binary(actor_user_id),
        do: hit({:team_ws_invite_actor, org_id, actor_user_id}, actor_burst, actor_burst / 3_600),
        else: :ok
    end
  end

  @doc """
  Consume the per-binding resend token. `:start` (a new bind) only starts the
  cooldown and never fails; `:resend` fails with `:invite_cooldown` while it
  runs.
  """
  @spec check_cooldown(Ecto.UUID.t(), :start | :resend) ::
          :ok | {:error, :invite_cooldown | :rate_limiter_unavailable}
  def check_cooldown(binding_id, mode) when is_binary(binding_id) do
    seconds = limit(:resend_cooldown_seconds)

    case hit({:team_ws_invite_binding, binding_id}, 1, 1 / seconds) do
      :ok -> :ok
      {:error, _reason} when mode == :start -> :ok
      {:error, :invite_rate_limited} -> {:error, :invite_cooldown}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Insert the durable send row. Call inside the binding's transaction, after
  the binding write.
  """
  @spec enqueue_in_tx(OrgMemberCommaBinding.t(), String.t()) ::
          {:ok, BridgeForTeams.Schema.ReconcileOutbox.t()} | {:error, Ecto.Changeset.t()}
  def enqueue_in_tx(%OrgMemberCommaBinding{} = binding, kind) when kind in ["invite", "resend"] do
    Outbox.enqueue(@aggregate, binding.id, @op, %{
      "binding_id" => binding.id,
      "binding_version" => binding.binding_version,
      "org_id" => binding.org_id,
      "kind" => kind,
      "enqueued_at_ms" => SystemsClock.system_time(:millisecond)
    })
  end

  @doc """
  Reconciler entry point: send the invitation a row describes.

  Returns `{:ok, outcome}` when the row is settled (sent, stale, or mail not
  configured), `{:error, {:transient, reason}}` to retry, or `{:error, reason}`
  when Postmark rejects the message or the row expired.
  """
  @spec deliver(map()) :: {:ok, atom()} | {:error, term()}
  def deliver(%{} = payload) do
    binding_id = payload["binding_id"]
    version = payload["binding_version"]

    with {:ok, binding} <- current_pending(binding_id, version),
         :ok <- fresh(payload["enqueued_at_ms"]),
         %Organization{} = org <- Repo.get(Organization, binding.org_id) do
      impl = delivery()

      if impl.configured?() do
        {subject, body} = render(binding, org, inviter(binding), member(binding))

        case impl.deliver_invite(binding.comma_email, subject, body) do
          {:ok, _ref} -> {:ok, :sent}
          {:error, reason} -> classify_error(reason)
        end
      else
        Logger.warning("bridge_for_teams.team_workspace_invite.mail_not_configured")
        {:ok, :mail_not_configured}
      end
    else
      {:stale, outcome} -> {:ok, outcome}
      {:error, _reason} = error -> error
      nil -> {:ok, :org_missing}
    end
  end

  @doc """
  The invitation email: `{subject, body}`. `inviter` and `member` may be nil.
  """
  @spec render(OrgMemberCommaBinding.t(), Organization.t(), User.t() | nil, User.t() | nil) ::
          {String.t(), String.t()}
  def render(%OrgMemberCommaBinding{} = binding, %Organization{} = org, inviter, member) do
    template(locale(org, member), org.name, inviter_label(inviter), binding.comma_email)
  end

  @doc "Inviter name and email for a binding's `bound_by_user` (either may be nil)."
  @spec inviter_fields(User.t() | nil) :: %{String.t() => String.t() | nil}
  def inviter_fields(%User{} = user),
    do: %{"invited_by_name" => trimmed(user.name), "invited_by_email" => trimmed(user.email)}

  def inviter_fields(_user), do: %{"invited_by_name" => nil, "invited_by_email" => nil}

  defp template(:zh, org_name, inviter, comma_email) do
    {"#{inviter || org_name} 邀请你加入「#{org_name}」的 Comma 公司工作空间",
     """
     #{inviter || "「#{org_name}」的管理员"}邀请你用 #{comma_email} 加入「#{org_name}」在 Comma 上的公司工作空间。

     公司工作空间和你的个人工作空间相互隔离：组织只能看到和管理公司工作空间，看不到你个人工作空间里的任何内容。

     接受邀请：#{open_line(:zh)}用 #{comma_email} 登录，在左上角的邀请提示里点「接受」。如果不想加入，也可以在那里拒绝。

     如果你不认识这个组织或邀请人，忽略这封邮件即可；不接受就不会创建任何工作空间。
     """}
  end

  defp template(:en, org_name, inviter, comma_email) do
    {"#{inviter || org_name} invited you to the #{org_name} team workspace on Comma",
     """
     #{inviter || "An admin of #{org_name}"} invited you to join the #{org_name} team workspace on Comma as #{comma_email}.

     The team workspace is separate from your personal workspace: the organization can see and manage only the team workspace, never anything in your personal workspace.

     To accept: #{open_line(:en)}sign in as #{comma_email}, and choose Accept in the invitation notice at the top left. You can also decline it there.

     If you do not know this organization or the person who invited you, ignore this email. Nothing is created unless you accept.
     """}
  end

  defp open_line(locale) do
    case SystemsRuntime.get_env(:comma_web, :web_cookie_origin) do
      origin when is_binary(origin) and origin != "" and locale == :zh -> "打开 Comma（#{origin}），"
      origin when is_binary(origin) and origin != "" -> "open Comma (#{origin}), "
      _ when locale == :zh -> "打开 Comma，"
      _ -> "open Comma, "
    end
  end

  defp inviter_label(%User{} = user) do
    case {trimmed(user.name), trimmed(user.email)} do
      {nil, nil} -> nil
      {nil, email} -> email
      {name, nil} -> name
      {name, email} -> "#{name} (#{email})"
    end
  end

  defp inviter_label(_user), do: nil

  defp locale(_org, %User{preferred_locale: "zh_Hans"}), do: :zh
  defp locale(_org, %User{preferred_locale: "en"}), do: :en
  defp locale(%Organization{default_locale: "zh_Hans"}, _member), do: :zh
  defp locale(_org, _member), do: :en

  defp current_pending(binding_id, version) when is_binary(binding_id) do
    case Repo.get(OrgMemberCommaBinding, binding_id) do
      %OrgMemberCommaBinding{status: status, binding_version: ^version} = binding
      when status in @pending_statuses ->
        {:ok, binding}

      _gone_or_moved_on ->
        {:stale, :stale_binding}
    end
  end

  defp current_pending(_binding_id, _version), do: {:stale, :stale_binding}

  defp fresh(enqueued_at_ms) when is_integer(enqueued_at_ms) do
    if SystemsClock.system_time(:millisecond) - enqueued_at_ms > @max_age_ms,
      do: {:error, :invite_expired},
      else: :ok
  end

  defp fresh(_enqueued_at_ms), do: {:error, :invite_expired}

  defp inviter(%OrgMemberCommaBinding{bound_by_user_id: id}) when is_binary(id),
    do: Repo.get(User, id)

  defp inviter(_binding), do: nil

  defp member(%OrgMemberCommaBinding{user_id: id}) when is_binary(id), do: Repo.get(User, id)
  defp member(_binding), do: nil

  # Errors carry no addresses or content (`SalixStore.Postmark`).
  defp classify_error({:transport, _reason}), do: {:error, {:transient, :transport}}

  defp classify_error({:postmark, status, _code}) when status == 429 or status >= 500,
    do: {:error, {:transient, {:postmark, status}}}

  defp classify_error({:postmark, status, code}), do: {:error, {:postmark_rejected, status, code}}
  defp classify_error(:not_configured), do: {:ok, :mail_not_configured}
  defp classify_error(_reason), do: {:error, {:transient, :unknown}}

  defp hit(key, burst, rate) do
    case RateLimit.hit(key, 1, burst: burst, rate: rate, policy: :team_workspace_invite) do
      {:ok, _remaining} -> :ok
      {:error, :rate_limited} -> {:error, :invite_rate_limited}
      {:error, reason} -> {:error, reason}
    end
  end

  defp limit(key) do
    :bridge_for_teams_core
    |> SystemsRuntime.get_env(:team_workspace_invite_limits, [])
    |> Keyword.get(key, Keyword.fetch!(@default_limits, key))
  end

  defp delivery do
    SystemsRuntime.get_env(
      :bridge_for_teams_core,
      :team_workspace_invite_delivery,
      __MODULE__.Delivery.Postmark
    )
  end

  defp trimmed(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trimmed(_value), do: nil
end
