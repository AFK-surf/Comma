defmodule Mix.Tasks.Salix.ChatPresence.SeedObservations do
  use Mix.Task

  @shortdoc "Seeds IM chat presence from QQ and Telegram S3 observations"

  @moduledoc """
  Imports one page of group observations for a current CFT Connect.
  The task inserts missing projection rows and leaves the source records intact.

      mix salix.chat_presence.seed_observations GROUP_ID CONNECT_ID
      mix salix.chat_presence.seed_observations GROUP_ID CONNECT_ID --cursor CURSOR

  Repeat with each returned cursor until the task reports completion.
  """

  @impl Mix.Task
  def run(args) do
    {opts, ids, invalid} = OptionParser.parse(args, strict: [cursor: :string])

    case {ids, invalid} do
      {[group, connect_id], []} ->
        seed_page(group, connect_id, opts[:cursor])

      _ ->
        Mix.raise(
          "usage: mix salix.chat_presence.seed_observations GROUP_ID CONNECT_ID [--cursor CURSOR]"
        )
    end
  end

  defp seed_page(group, connect_id, cursor) do
    Mix.Task.run("app.start")

    with {:ok, connect} <- SalixIM.ProviderConnects.get_active_connect_by_id(group, connect_id),
         {:ok, count, next} <- SalixIM.ChatPresence.Observed.seed_page(connect, cursor) do
      Mix.shell().info("Inserted #{count} group observations.")

      if next,
        do: Mix.shell().info("Continue with --cursor #{inspect(next)}."),
        else: Mix.shell().info("Import complete.")
    else
      {:error, reason} ->
        Mix.raise("Could not seed group observations: #{inspect(reason, limit: 5)}")
    end
  end
end
