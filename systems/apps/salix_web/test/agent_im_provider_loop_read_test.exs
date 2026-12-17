defmodule Salix.Bindings.AgentIMProviderLoopReadTest do
  @moduledoc """
  The production IM provider binding lists the provider message reads a
  background Loop may call.
  """
  use ExUnit.Case, async: false

  alias SalixAgent.Loops.Capabilities
  alias SalixAgent.Tools.ImRouter

  setup do
    previous = SystemsRuntime.get_env(:salix_agent, :im_provider_mod)
    SystemsRuntime.put_env(:salix_agent, :im_provider_mod, Salix.Bindings.AgentIMProvider)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_agent, :im_provider_mod, previous),
        else: SystemsRuntime.delete_env(:salix_agent, :im_provider_mod)
    end)
  end

  test "Loop reads under the production binding are the Feishu, Lark and Slack message reads" do
    for names <- [ImRouter.loop_read_tool_names(), Capabilities.allowed_names()] do
      for provider <- ~w(feishu lark),
          api <- ~w(get_thread_replies get_chat_history get_message search_messages),
          do: assert("im_api.#{provider}.#{api}" in names)

      assert "im_api.slack.get_channel_history" in names
      assert "im_api.slack.get_thread_replies" in names

      for name <-
            ~w(im_api.slack.search im_api.slack.fetch_file im_api.slack.list_channels im_api.slack.post_channel_message im_api.slack.reply_message),
          do: refute(name in names, "#{name} must not be callable")
    end
  end
end
