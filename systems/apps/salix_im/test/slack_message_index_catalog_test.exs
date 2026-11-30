defmodule SalixIM.SlackMessageIndexCatalogTest do
  @moduledoc """
  Slack operation listings follow where the group message index runs: where it
  is inactive (production), `slack.message_search` and `slack.semantic_search`
  are absent from the API list and the manual. Dispatch metadata keeps them, so
  a direct call still reaches the operation's own unavailable error.
  """
  use SystemsClock.Case, async: false

  alias SalixIM.Provider.{Manuals, OperationRegistry}

  defmodule ActiveReader do
    @moduledoc false
    def active?, do: true
  end

  defmodule InactiveReader do
    @moduledoc false
    def active?, do: false
  end

  @index_ops ~w(slack.message_search slack.semantic_search)

  setup do
    previous = SystemsRuntime.get_env(:salix_im, :slack_message_search_reader)

    on_exit(fn ->
      if previous,
        do: SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, previous),
        else: SystemsRuntime.delete_env(:salix_im, :slack_message_search_reader)
    end)
  end

  test "a reader without active?/0 counts as inactive" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, __MODULE__)

    for listed <- listings(), op <- @index_ops, do: refute(op in listed, op)
  end

  test "an inactive message index hides its operations from every Slack listing" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, InactiveReader)

    for listed <- listings(), op <- @index_ops, do: refute(op in listed, op)

    for op <- @index_ops,
        do: assert({:ok, %{"safety" => "read"}} = OperationRegistry.metadata("slack", op))

    assert "slack.search" in OperationRegistry.api_names("slack")
  end

  test "an active message index lists its operations" do
    SystemsRuntime.put_env(:salix_im, :slack_message_search_reader, ActiveReader)

    for listed <- listings(), op <- @index_ops, do: assert(op in listed, op)

    assert {:ok, %{"safety" => "read"}} =
             OperationRegistry.metadata("slack", "slack.message_search")
  end

  defp listings do
    [
      OperationRegistry.api_names("slack"),
      Enum.map(OperationRegistry.manual_api_entries("slack"), & &1["name"]),
      Manuals.api_names("slack")
    ]
  end
end
