defmodule SalixVoice.LiveControl.Supervisor do
  alias SystemsRuntime.DynamicSupervisor

  def child_spec(_), do: DynamicSupervisor.child_spec(name: __MODULE__, strategy: :one_for_one)

  def start(args),
    do: DynamicSupervisor.start_child(__MODULE__, {SalixVoice.LiveControl.Session, args})
end
