defmodule CommaWeb.MonoidLink.Supervisor do
  @moduledoc """
  Isolated `:rest_for_one` supervisor for the `monoid.link` bot bridge.

  Orders `[Registry, Tasks, AsrTasks, Sessions]` so that OTP's reverse shutdown
  stops `Sessions` first while `Tasks` and `AsrTasks` are still alive, allowing
  sessions and listeners to cancel and drain in-flight CLI/LLM/ASR tasks cleanly
  before exit. Cross-node uniqueness, per-user caps, and routing use
  strong-consistency OTP `:global` directly.
  """

  use Supervisor

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    Supervisor.start_link(__MODULE__, opts, name: name)
  end

  @impl true
  def init(_opts) do
    children = [
      SystemsRuntime.Registry.child_spec(keys: :unique, name: CommaWeb.MonoidLink.Registry),
      {SystemsRuntime.TaskSupervisor, name: CommaWeb.MonoidLink.Tasks, max_children: 32},
      {SystemsRuntime.TaskSupervisor, name: CommaWeb.MonoidLink.AsrTasks, max_children: 32},
      {SystemsRuntime.DynamicSupervisor, name: CommaWeb.MonoidLink.Sessions}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
