defmodule Comma.Data.PersonalIMSendAudit do
  @moduledoc """
  Append-only immutable audit row for personal IM send attempts (sent, declined,
  or failed). Has no `updated_at` column and exposes only an insert changeset.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @providers ~w(feishu lark slack)
  @target_types ~w(chat_id open_id)
  @approval_modes ~w(card allowlist direct)
  @statuses ~w(sent declined failed)

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "comma_personal_im_send_audits" do
    field(:tenant_id, :string)
    field(:workspace_id, :string)
    field(:group_id, :string)
    field(:org_id, :string)
    field(:actor_user_id, :string)
    field(:sender_open_id, :string)
    field(:provider, :string)
    field(:target_type, :string)
    field(:target_id, :string)
    field(:reply_to_message_id, :string)
    field(:content_sha256, :string)
    field(:attribution_applied, :boolean, default: false)
    field(:approval_mode, :string)
    field(:request_id, :string)
    field(:status, :string)
    field(:provider_message_id, :string)
    field(:error_code, :string)
    field(:inserted_at, :utc_datetime_usec)
  end

  def insert_changeset(attrs) when is_map(attrs) do
    %__MODULE__{}
    |> cast(attrs, [
      :tenant_id,
      :workspace_id,
      :group_id,
      :org_id,
      :actor_user_id,
      :sender_open_id,
      :provider,
      :target_type,
      :target_id,
      :reply_to_message_id,
      :content_sha256,
      :attribution_applied,
      :approval_mode,
      :request_id,
      :status,
      :provider_message_id,
      :error_code
    ])
    |> put_change(:inserted_at, SystemsClock.timestamp(:utc_datetime_usec))
    |> validate_required([
      :tenant_id,
      :workspace_id,
      :group_id,
      :actor_user_id,
      :provider,
      :target_type,
      :target_id,
      :content_sha256,
      :attribution_applied,
      :approval_mode,
      :status,
      :inserted_at
    ])
    |> validate_inclusion(:provider, @providers)
    |> validate_inclusion(:target_type, @target_types)
    |> validate_inclusion(:approval_mode, @approval_modes)
    |> validate_inclusion(:status, @statuses)
  end
end
