Code.require_file("support/colab_oauth.ex", __DIR__)
Code.require_file("support/proactive_turn.ex", __DIR__)
Code.require_file("support/repo_sandbox.ex", __DIR__)
Code.require_file("support/convergence.ex", __DIR__)
Code.require_file("support/conversation_faults.ex", __DIR__)
Code.require_file("support/workers.ex", __DIR__)

Code.require_file("support/auth_abuse.ex", __DIR__)
Code.require_file("support/router_client.ex", __DIR__)
Code.require_file("support/task_request_support.ex", __DIR__)
Code.require_file("support/task_request_accepted_support.ex", __DIR__)
Code.require_file("support/local_recommendation_flow_support.ex", __DIR__)
Code.require_file("support/swarm_task_request_support.ex", __DIR__)

ExUnit.start(exclude: [:live_llm])

# Seed the migrated Salix baseline (cutover markers) and match the completed
# online-release state used by the other product suites, including when
# CommaWeb tests run without loading the BFT test helpers or after a suite
# that left other cutover markers behind.
SalixStore.RepoTestSetup.ensure!()
:ok = SalixStore.AgentConfigurationRollout.open()
:ok = SalixStore.AgentConfigurationRollout.complete()

# Tests check out Comma.Repo connections; do not depend on comma_core's helper
# having run first in this VM.
Ecto.Adapters.SQL.Sandbox.mode(Comma.Repo, :manual)
:ok = SystemsRuntime.DbClock.install!(Comma.Repo)

# One `mix test` VM runs several apps' suites in turn. Hand the next suite the
# Sandbox's initial :auto mode instead of this suite's :manual one.
ExUnit.after_suite(fn _ ->
  for repo <- [Comma.Repo, BillingCore.Repo], SystemsRuntime.Proc.whereis(repo) do
    Ecto.Adapters.SQL.Sandbox.mode(repo, :auto)
  end
end)
