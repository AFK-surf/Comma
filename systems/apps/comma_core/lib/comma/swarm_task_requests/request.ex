defmodule Comma.SwarmTaskRequests.Request do
  @moduledoc false
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  schema "comma_swarm_task_requests" do
    field(:requester_user_id, :string)
    field(:workspace_id, :string)
    field(:sender_group_id, :string)
    field(:source_kind, :string)
    field(:client_request_id, :string)
    field(:org_id, Ecto.UUID)
    field(:org_name, :string)
    field(:project_id, Ecto.UUID)
    field(:swarm_name, :string)
    field(:dashboard_url, :string)
    field(:salix_group_id, :string)
    field(:bft_user_id, Ecto.UUID)
    field(:membership_id, Ecto.UUID)
    field(:personal_link_version, :integer)
    field(:binding_id, Ecto.UUID)
    field(:binding_version, :integer)
    field(:title, :string)
    field(:content, :string)
    field(:status, :string, default: "pending")
    field(:task_conversation_id, :string)
    field(:task_status_version, :integer)
    field(:dispatch_job_id, :integer)
    field(:next_reconcile_at, :utc_datetime_usec)
    field(:report_content, :string)
    field(:reported_at, :utc_datetime_usec)
    field(:error_reason, :string)

    timestamps(
      type: :utc_datetime_usec,
      autogenerate: {SystemsClock, :timestamp, [:utc_datetime_usec]}
    )
  end
end
