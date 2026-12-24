defmodule SalixIM.Ports.GroupTriageFork do
  @moduledoc """
  Cloud in-memory read-only fork evaluator for `:operator` group chat triage.

  Evaluates an unaddressed group batch using a read-only snapshot of the
  Router's recent same-chat conversation and allowed workspace files without
  mutating the Router's durable session, writing to Postgres/S3, or blocking
  active Router turns.

  Supported decisions:
  * `%{"kind" => "silence", "reason_code" => String.t()}`
  * `%{"kind" => "reply", "text" => String.t()}`
  * `%{"kind" => "escalate", "summary" => String.t()}` (internal-only chats only)
  """

  @type decision ::
          %{required(String.t()) => String.t()}

  @callback evaluate(request :: map(), identity :: map(), opts :: keyword()) ::
              {:ok, decision()} | {:error, term()}

  @callback reserve_egress(identity :: map()) :: term()
  @callback record_egress(identity :: map(), payload :: map(), reservation :: term()) :: :ok

  @optional_callbacks reserve_egress: 1, record_egress: 3
end
